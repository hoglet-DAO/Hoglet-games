module zap_addr::zap_router_lottery {
    use std::error;
    use std::signer;
    use std::vector;

    use supra_framework::account::{Self, SignerCapability};
    use supra_framework::chain_id;
    use supra_framework::coin;
    use supra_framework::event;
    use supra_framework::fungible_asset::{Self, FungibleAsset, Metadata};
    use supra_framework::object::{Self, Object};
    use supra_framework::primary_fungible_store;
    use supra_framework::timestamp;

    use dfmm_framework::asset_util;
    use dfmm_framework::iAsset;
    use hoglet_buffer::manager as buffer_manager;
    use no_loss_lottery::no_loss_lottery;
    use spike_amm::amm_router;

    // ==================================================================================
    //                                   CONSTANTS
    // ==================================================================================

    const E_ZERO_AMOUNT: u64 = 1;
    const E_EXPIRED: u64 = 3;
    const E_INVALID_PATH: u64 = 4;
    const E_INSUFFICIENT_OUTPUT: u64 = 5;

    const ROUTER_SEED: vector<u8> = b"HOGLET_LOTTERY_ZAP_ROUTER_V1";

    // ==================================================================================
    //                                    STRUCTS
    // ==================================================================================

    struct RouterState has key {
        router_cap: SignerCapability,
        router_address: address,
    }

    #[event]
    struct ZapDeposited has copy, drop, store {
        user: address,
        iasset: Object<Metadata>,
        iasset_amount: u64,
        used_buffer: bool,
    }

    // ==================================================================================
    //                                INITIALIZATION
    // ==================================================================================

    fun init_module(package_signer: &signer) {
        let (router_signer, router_cap) = account::create_resource_account(package_signer, ROUTER_SEED);
        let router_address = signer::address_of(&router_signer);
        move_to(package_signer, RouterState {
            router_cap,
            router_address,
        });
    }

    // ==================================================================================
    //                                INTERNAL HELPERS
    // ==================================================================================

    fun derive_iasset_from_base(base_metadata: Object<Metadata>): Object<Metadata> {
        iAsset::get_iasset_metadata(
            asset_util::get_fa_key(base_metadata),
            (chain_id::get() as u64)
        )
    }

    fun execute_zap(
        account: &signer,
        fa_in: FungibleAsset,
        min_iasset_out: u64,
        path: vector<address>,
        use_buffer: bool,
        deadline: u64
    ) acquires RouterState {
        assert!(timestamp::now_seconds() <= deadline, error::invalid_state(E_EXPIRED));
        let len = vector::length(&path);
        assert!(len >= 1, error::invalid_argument(E_INVALID_PATH));

        let input_addr = object::object_address(&fungible_asset::metadata_from_asset(&fa_in));
        assert!(input_addr == *vector::borrow(&path, 0), error::invalid_argument(E_INVALID_PATH));

        let user = signer::address_of(account);
        let current = fa_in;

        // 1. Optional AMM multi-hop swap when path has >= 2 tokens.
        let i = 1;
        while (i < len) {
            let next_token = object::address_to_object<Metadata>(*vector::borrow(&path, i));
            current = amm_router::swap(account, current, next_token, user);
            i = i + 1;
        };

        // 2. Buffer 1:1 exchange with automatic AMM fallback if Buffer lacks stock or is paused.
        let used_buffer = false;
        let iasset_fa = if (use_buffer) {
            let base_metadata = fungible_asset::metadata_from_asset(&current);
            let iasset_metadata = derive_iasset_from_base(base_metadata);
            let base_amount = fungible_asset::amount(&current);

            let state = borrow_global<RouterState>(@zap_addr);
            if (!buffer_manager::is_paused()
                && buffer_manager::is_whitelisted(state.router_address)
                && fungible_asset::decimals(base_metadata) == fungible_asset::decimals(iasset_metadata)
                && buffer_manager::get_available_iasset_stock(iasset_metadata) >= base_amount) {
                let router_signer = account::create_signer_with_capability(&state.router_cap);
                used_buffer = true;
                buffer_manager::exchange_fa_for_launch(&router_signer, current, iasset_metadata)
            } else {
                amm_router::swap(account, current, iasset_metadata, user)
            }
        } else {
            current
        };

        let iasset_metadata = fungible_asset::metadata_from_asset(&iasset_fa);
        let iasset_amount = fungible_asset::amount(&iasset_fa);
        assert!(iasset_amount >= min_iasset_out, error::invalid_state(E_INSUFFICIENT_OUTPUT));

        no_loss_lottery::deposit_fa_for(account, iasset_fa);

        event::emit(ZapDeposited {
            user,
            iasset: iasset_metadata,
            iasset_amount,
            used_buffer,
        });
    }

    // ==================================================================================
    //                                 1-CLICK ZAP ENTRY
    // ==================================================================================

    /// Universal 1-Click ZAP for native Fungible Assets.
    /// - path = [SUPRA], use_buffer = true  -> Direct 1:1 Buffer (AMM fallback if out of stock)
    /// - path = [TOKEN, SUPRA], use_buffer = true -> AMM swap + Buffer (or AMM fallback)
    /// - path = [TOKEN, iSUPRA], use_buffer = false -> Direct AMM swap to iAsset
    public entry fun zap_fa(
        account: &signer,
        amount_in: u64,
        min_iasset_out: u64,
        path: vector<address>,
        use_buffer: bool,
        deadline: u64
    ) acquires RouterState {
        assert!(amount_in > 0, error::invalid_argument(E_ZERO_AMOUNT));
        assert!(vector::length(&path) >= 1, error::invalid_argument(E_INVALID_PATH));

        let input_obj = object::address_to_object<Metadata>(*vector::borrow(&path, 0));
        let fa_in = primary_fungible_store::withdraw(account, input_obj, amount_in);
        execute_zap(account, fa_in, min_iasset_out, path, use_buffer, deadline);
    }

    /// Universal 1-Click ZAP for legacy CoinType (reads both CoinStore and paired FA).
    public entry fun zap_coin<CoinIn>(
        account: &signer,
        amount_in: u64,
        min_iasset_out: u64,
        path: vector<address>,
        use_buffer: bool,
        deadline: u64
    ) acquires RouterState {
        assert!(amount_in > 0, error::invalid_argument(E_ZERO_AMOUNT));
        let coins = coin::withdraw<CoinIn>(account, amount_in);
        let fa_in = coin::coin_to_fungible_asset(coins);
        execute_zap(account, fa_in, min_iasset_out, path, use_buffer, deadline);
    }

    // ==================================================================================
    //                                      VIEWS
    // ==================================================================================

    // Whitelist this address in `hoglet_buffer::manager::add_to_whitelist` after deploy.
    #[view]
    public fun get_router_address(): address acquires RouterState {
        borrow_global<RouterState>(@zap_addr).router_address
    }

    #[view]
    public fun preview_iasset(base_metadata: Object<Metadata>): Object<Metadata> {
        derive_iasset_from_base(base_metadata)
    }
}
