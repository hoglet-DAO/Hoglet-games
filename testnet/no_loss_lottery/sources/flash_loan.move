module no_loss_lottery::flash_loan {
    use std::error;
    use std::signer;

    use aptos_std::table::{Self, Table};

    use supra_framework::event;
    use supra_framework::fungible_asset::{Self, FungibleAsset, Metadata};
    use supra_framework::object::{Self, Object};
    use supra_framework::primary_fungible_store;

    use no_loss_lottery::no_loss_lottery;

    // ==================================================================================
    //                                   CONSTANTS
    // ==================================================================================

    const E_NOT_ADMIN: u64 = 1;
    const E_FLASH_LOANS_DISABLED: u64 = 2;
    const E_ZERO_AMOUNT: u64 = 3;
    const E_REPAY_SHORTFALL: u64 = 4;
    const E_INVALID_ASSET: u64 = 5;
    const E_REENTRANCY_LOCKED: u64 = 6;
    const E_EXCEEDS_MAX_LOAN: u64 = 7;
    const E_INVALID_CONFIG: u64 = 8;
    const E_ZERO_ADDRESS: u64 = 9;

    const BPS_DENOMINATOR: u64 = 10_000;
    const MAX_FEE_BPS: u64 = 500; // 5% safety cap
    const DEFAULT_FEE_BPS: u64 = 5; // 0.05%
    const DEFAULT_MIN_FEE: u64 = 1_000;
    const DEFAULT_MAX_LOAN_BPS: u64 = 9_000; // Max 90% of vault balance per loan

    // ==================================================================================
    //                                    STRUCTS
    // ==================================================================================

    struct FlashLoanConfig has key {
        fee_recipient: address,
        fee_bps: u64,
        min_fee: u64,
        max_loan_bps: u64,
        active_loan: bool,
        total_loans_count: u64,
        total_fees_by_asset: Table<address, u128>,
    }

    /// Hot-potato receipt: has no `copy`, `drop`, or `store`, so it must be repaid in the same tx.
    struct FlashLoanReceipt {
        iasset_metadata: Object<Metadata>,
        borrowed_amount: u64,
        fee_amount: u64,
        vault_balance_before: u64,
    }

    // ==================================================================================
    //                                    EVENTS
    // ==================================================================================

    #[event]
    struct FlashLoanBorrowed has copy, drop, store {
        asset: Object<Metadata>,
        amount: u64,
        fee: u64,
    }

    #[event]
    struct FlashLoanRepaid has copy, drop, store {
        asset: Object<Metadata>,
        returned: u64,
        fee_paid: u64,
        fee_recipient: address,
    }

    #[event]
    struct FlashLoanConfigUpdated has copy, drop, store {
        fee_recipient: address,
        fee_bps: u64,
        min_fee: u64,
        max_loan_bps: u64,
    }

    // ==================================================================================
    //                                INITIALIZATION
    // ==================================================================================

    fun init_module(package_signer: &signer) {
        move_to(package_signer, FlashLoanConfig {
            fee_recipient: @FACTORY,
            fee_bps: DEFAULT_FEE_BPS,
            min_fee: DEFAULT_MIN_FEE,
            max_loan_bps: DEFAULT_MAX_LOAN_BPS,
            active_loan: false,
            total_loans_count: 0,
            total_fees_by_asset: table::new(),
        });
    }

    // ==================================================================================
    //                               CORE FLASH LOAN FLOW
    // ==================================================================================

    public fun borrow(
        iasset_metadata: Object<Metadata>,
        amount: u64
    ): (FungibleAsset, FlashLoanReceipt) acquires FlashLoanConfig {
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));
        assert!(no_loss_lottery::is_flash_loans_enabled(), error::invalid_state(E_FLASH_LOANS_DISABLED));
        assert!(!no_loss_lottery::is_awaiting_randomness(), error::invalid_state(E_FLASH_LOANS_DISABLED));

        let cfg = borrow_global_mut<FlashLoanConfig>(@no_loss_lottery);
        assert!(!cfg.active_loan, error::invalid_state(E_REENTRANCY_LOCKED));

        let vault_balance = no_loss_lottery::get_vault_asset_balance(iasset_metadata);
        let max_borrowable = ((((vault_balance as u128) * (cfg.max_loan_bps as u128)) / (BPS_DENOMINATOR as u128)) as u64);
        assert!(amount <= max_borrowable, error::invalid_argument(E_EXCEEDS_MAX_LOAN));

        let fee = compute_fee(amount, cfg.fee_bps, cfg.min_fee);
        cfg.active_loan = true;
        cfg.total_loans_count = cfg.total_loans_count + 1;

        let fa = no_loss_lottery::flash_withdraw(iasset_metadata, amount);
        let receipt = FlashLoanReceipt {
            iasset_metadata,
            borrowed_amount: amount,
            fee_amount: fee,
            vault_balance_before: vault_balance,
        };

        event::emit(FlashLoanBorrowed {
            asset: iasset_metadata,
            amount,
            fee,
        });

        (fa, receipt)
    }

    public fun repay(fa: FungibleAsset, receipt: FlashLoanReceipt) acquires FlashLoanConfig {
        let FlashLoanReceipt {
            iasset_metadata,
            borrowed_amount,
            fee_amount,
            vault_balance_before,
        } = receipt;

        assert!(
            fungible_asset::metadata_from_asset(&fa) == iasset_metadata,
            error::invalid_argument(E_INVALID_ASSET)
        );

        let returned = fungible_asset::amount(&fa);
        assert!(returned >= borrowed_amount + fee_amount, error::invalid_argument(E_REPAY_SHORTFALL));
        let fee_paid = returned - borrowed_amount;

        let cfg = borrow_global_mut<FlashLoanConfig>(@no_loss_lottery);
        cfg.active_loan = false;
        let fee_recipient = cfg.fee_recipient;

        let asset_addr = object::object_address(&iasset_metadata);
        if (table::contains(&cfg.total_fees_by_asset, asset_addr)) {
            let total = table::borrow_mut(&mut cfg.total_fees_by_asset, asset_addr);
            *total = *total + (fee_paid as u128);
        } else {
            table::add(&mut cfg.total_fees_by_asset, asset_addr, (fee_paid as u128));
        };

        if (fee_paid > 0) {
            let fee_fa = fungible_asset::extract(&mut fa, fee_paid);
            primary_fungible_store::deposit(fee_recipient, fee_fa);
        };
        no_loss_lottery::flash_deposit(fa);
        assert!(
            no_loss_lottery::get_vault_asset_balance(iasset_metadata) >= vault_balance_before,
            error::invalid_state(E_REPAY_SHORTFALL)
        );

        event::emit(FlashLoanRepaid {
            asset: iasset_metadata,
            returned,
            fee_paid,
            fee_recipient,
        });
    }

    fun compute_fee(amount: u64, fee_bps: u64, min_fee: u64): u64 {
        let raw_fee = ((((amount as u128) * (fee_bps as u128)) / (BPS_DENOMINATOR as u128)) as u64);
        if (raw_fee < min_fee) { min_fee } else { raw_fee }
    }

    // ==================================================================================
    //                                 ADMIN CONTROLS
    // ==================================================================================

    public entry fun set_flash_loan_config(
        admin: &signer,
        fee_recipient: address,
        fee_bps: u64,
        min_fee: u64,
        max_loan_bps: u64
    ) acquires FlashLoanConfig {
        assert!(no_loss_lottery::is_admin(signer::address_of(admin)), error::permission_denied(E_NOT_ADMIN));
        assert!(fee_recipient != @0x0, error::invalid_argument(E_ZERO_ADDRESS));
        assert!(fee_bps <= MAX_FEE_BPS, error::invalid_argument(E_INVALID_CONFIG));
        assert!(max_loan_bps > 0 && max_loan_bps <= BPS_DENOMINATOR, error::invalid_argument(E_INVALID_CONFIG));

        let cfg = borrow_global_mut<FlashLoanConfig>(@no_loss_lottery);
        cfg.fee_recipient = fee_recipient;
        cfg.fee_bps = fee_bps;
        cfg.min_fee = min_fee;
        cfg.max_loan_bps = max_loan_bps;

        event::emit(FlashLoanConfigUpdated {
            fee_recipient,
            fee_bps,
            min_fee,
            max_loan_bps,
        });
    }

    // ==================================================================================
    //                                    VIEWS
    // ==================================================================================

    #[view]
    public fun get_flash_loan_config(): (bool, address, u64, u64, u64, bool, u64) acquires FlashLoanConfig {
        let cfg = borrow_global<FlashLoanConfig>(@no_loss_lottery);
        (
            no_loss_lottery::is_flash_loans_enabled(),
            cfg.fee_recipient,
            cfg.fee_bps,
            cfg.min_fee,
            cfg.max_loan_bps,
            cfg.active_loan,
            cfg.total_loans_count
        )
    }

    #[view]
    public fun quote_fee(amount: u64): u64 acquires FlashLoanConfig {
        let cfg = borrow_global<FlashLoanConfig>(@no_loss_lottery);
        compute_fee(amount, cfg.fee_bps, cfg.min_fee)
    }

    #[view]
    public fun get_total_fees_collected(asset_address: address): u128 acquires FlashLoanConfig {
        let cfg = borrow_global<FlashLoanConfig>(@no_loss_lottery);
        if (table::contains(&cfg.total_fees_by_asset, asset_address)) {
            *table::borrow(&cfg.total_fees_by_asset, asset_address)
        } else {
            0
        }
    }
}
