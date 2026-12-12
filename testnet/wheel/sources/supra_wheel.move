module roulette_addr::supra_wheel {
    use std::error;
    use std::option::{Self, Option};
    use std::signer;
    use std::string::{Self, String};
    use std::vector;

    use aptos_std::table::{Self, Table};

    use supra_framework::account::{Self, SignerCapability};
    use supra_framework::coin;
    use supra_framework::dispatchable_fungible_asset;
    use supra_framework::event::{Self, EventHandle};
    use supra_framework::fungible_asset::{Self, Metadata};
    use supra_framework::object;
    use supra_framework::primary_fungible_store;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::timestamp;

    use aptos_token::token;
    use aptos_token_objects::token as token_v2;

    use supra_addr::deposit::SupraVRFPermit;
    use game_addr::dvrf_manager;

    // ==================================================================================
    //                                   CONSTANTS
    // ==================================================================================

    const E_NOT_ADMIN: u64 = 1;
    const E_GAME_PAUSED: u64 = 2;
    const E_NO_PRIZES: u64 = 6;
    const E_INVALID_INDEX: u64 = 10;
    const E_ZERO_AMOUNT: u64 = 12;
    const E_ZERO_ADDRESS: u64 = 13;
    const E_SAME_ADMIN: u64 = 14;
    const E_SELF_ADMIN: u64 = 15;
    const E_INVALID_WEIGHT: u64 = 16;
    const E_INVALID_TIMEOUT: u64 = 17;
    const E_COIN_NOT_PAIRED: u64 = 18;
    const E_NOT_PENDING_ADMIN: u64 = 19;
    const E_INVALID_STOCK: u64 = 20;
    const E_INSUFFICIENT_TREASURY: u64 = 21;
    const E_TOO_MANY_PENDING: u64 = 22;
    const E_SPINS_PENDING: u64 = 23;
    const E_PLAYER_FROZEN: u64 = 24;
    const E_NOT_FA_PRIZE: u64 = 25;

    const PRIZE_TYPE_FA: u8 = 1;
    const PRIZE_TYPE_NFT_V1: u8 = 2;
    const PRIZE_TYPE_NFT_V2: u8 = 3;
    const MIN_REFUND_TIMEOUT_SECONDS: u64 = 600;
    const MAX_PENDING_SPINS_PER_PLAYER: u64 = 16;

    // ==================================================================================
    //                                   STRUCTS
    // ==================================================================================

    struct WheelClient has store {}

    struct WheelConfig has key {
        admin: address,
        pending_admin: address,
        fee_recipient: address,
        spin_fee: u64,
        is_paused: bool,
        refund_timeout_seconds: u64,
    }

    struct Prize has store, drop, copy {
        prize_type: u8,
        reward_amount: u64,
        stock: u64,
        weight: u64,
        object_address: Option<address>,
        available_objects: vector<address>,
        available_v1_ids: vector<token::TokenId>,
        description: String,
        icon_url: String,
    }

    struct PrizeInfo has drop, copy, store {
        prize_index: u64,
        prize_type_id: u8,
        type_label: String,
        token_name: String,
        token_symbol: String,
        reward_amount: u64,
        decimals: u8,
        stock: u64,
        weight: u64,
        description: String,
        asset_address: String,
        icon_url: String,
    }

    struct PendingSpin has store, drop, copy {
        player: address,
        fee_paid: u64,
        timestamp: u64,
    }

    struct SpinResult has store, drop, copy {
        nonce: u64,
        player: address,
        is_win: bool,
        prize_description: String,
        amount_won: u64,
        timestamp: u64,
    }

    struct SpinEvent has drop, store {
        player: address,
        nonce: u64,
        fee: u64,
    }

    struct WinEvent has drop, store {
        player: address,
        nonce: u64,
        prize_desc: String,
        amount: u64,
        // Enough to recompute the pick offline: index = f(random % total_weight, weights)
        random_number: u256,
        winning_index: u64,
        total_weight: u128,
        weights: vector<u64>,
    }

    struct RefundEvent has drop, store {
        player: address,
        nonce: u64,
        reason: String,
        amount: u64,
    }

    struct V1ClaimedEvent has drop, store {
        player: address,
        token_id: token::TokenId,
    }

    /// Win that could not be delivered because the player's asset store is frozen.
    /// Kept as (asset, amount) so it can be paid later, like RPS unclaimed payouts.
    struct ClaimableFA has store, drop, copy {
        asset: address,
        amount: u64,
    }

    struct WheelState has key {
        prizes: vector<Prize>,
        treasury_cap: SignerCapability,
        vrf_permit: SupraVRFPermit<WheelClient>,
        reserved_spin_fees: u64,
        pending_spin_count: u64,
        pending_spins: Table<u64, PendingSpin>,
        completed_spins: Table<u64, SpinResult>,
        player_active_nonces: Table<address, vector<u64>>,
        /// Last nonce requested per player. Survives the dVRF callback, unlike
        /// `player_active_nonces`, so clients can always find the result.
        last_nonce: Table<address, u64>,
        claimable_v1_prizes: Table<address, vector<token::TokenId>>,
        claimable_fa_prizes: Table<address, vector<ClaimableFA>>,
        /// asset -> amount already won but not paid yet (player was frozen at callback).
        queued_fa_total: Table<address, u128>,
        spin_events: EventHandle<SpinEvent>,
        win_events: EventHandle<WinEvent>,
        refund_events: EventHandle<RefundEvent>,
        v1_claimed_events: EventHandle<V1ClaimedEvent>,
    }

    // ==================================================================================
    //                                INITIALIZATION
    // ==================================================================================

    fun init_module(package_signer: &signer) {
        let (resource_signer, resource_cap) = account::create_resource_account(
            package_signer,
            b"supra_wheel_treasury_v6"
        );
        let vrf_permit = dvrf_manager::register_game_with_config<WheelClient>(package_signer, 1, 0, 2);

        move_to(package_signer, WheelConfig {
            admin: @FACTORY,
            pending_admin: @0x0,
            fee_recipient: @FACTORY,
            spin_fee: 100_000_000, // 1 SUPRA
            is_paused: false,
            refund_timeout_seconds: 3600,
        });

        move_to(package_signer, WheelState {
            prizes: vector::empty(),
            treasury_cap: resource_cap,
            vrf_permit,
            reserved_spin_fees: 0,
            pending_spin_count: 0,
            pending_spins: table::new(),
            completed_spins: table::new(),
            player_active_nonces: table::new(),
            last_nonce: table::new(),
            claimable_v1_prizes: table::new(),
            claimable_fa_prizes: table::new(),
            queued_fa_total: table::new(),
            spin_events: account::new_event_handle<SpinEvent>(package_signer),
            win_events: account::new_event_handle<WinEvent>(package_signer),
            refund_events: account::new_event_handle<RefundEvent>(package_signer),
            v1_claimed_events: account::new_event_handle<V1ClaimedEvent>(package_signer),
        });

        if (!coin::is_account_registered<SupraCoin>(signer::address_of(&resource_signer))) {
            coin::register<SupraCoin>(&resource_signer);
        };

        token::initialize_token_store(&resource_signer);
        token::opt_in_direct_transfer(&resource_signer, true);
    }

    // ==================================================================================
    //                                INTERNAL HELPERS
    // ==================================================================================

    fun remove_active_nonce(
        player_active_nonces: &mut Table<address, vector<u64>>,
        player_addr: address,
        nonce: u64
    ) {
        if (table::contains(player_active_nonces, player_addr)) {
            let nonces = table::borrow_mut(player_active_nonces, player_addr);
            let (found, idx) = vector::index_of(nonces, &nonce);
            if (found) {
                vector::swap_remove(nonces, idx);
                if (vector::is_empty(nonces)) {
                    table::remove(player_active_nonces, player_addr);
                };
            };
        };
    }

    fun is_supra_fa(asset_addr: address): bool {
        let opt_meta = coin::paired_metadata<SupraCoin>();
        if (option::is_some(&opt_meta)) {
            object::object_address(option::borrow(&opt_meta)) == asset_addr
        } else {
            false
        }
    }

    fun available_fa_for_prizes(resource_addr: address, asset_addr: address, reserved_spin_fees: u64): u64 {
        let asset_obj = object::address_to_object<Metadata>(asset_addr);
        let bal = primary_fungible_store::balance(resource_addr, asset_obj);
        if (is_supra_fa(asset_addr)) {
            if (bal > reserved_spin_fees) { bal - reserved_spin_fees } else { 0 }
        } else {
            bal
        }
    }

    /// FA value already promised by defined prizes of this asset (amount * stock).
    /// Used to stop the admin from defining or withdrawing more than the pool can pay.
    fun committed_fa_prizes(prizes: &vector<Prize>, asset_addr: address): u128 {
        let total: u128 = 0;
        let i = 0;
        while (i < vector::length(prizes)) {
            let p = vector::borrow(prizes, i);
            if (p.prize_type == PRIZE_TYPE_FA
                && option::is_some(&p.object_address)
                && *option::borrow(&p.object_address) == asset_addr) {
                total = total + ((p.reward_amount as u128) * (p.stock as u128));
            };
            i = i + 1;
        };
        total
    }

    /// FA amount already won but not paid (player was frozen), per asset.
    fun queued_fa(table: &Table<address, u128>, asset_addr: address): u128 {
        if (table::contains(table, asset_addr)) {
            *table::borrow(table, asset_addr)
        } else {
            0
        }
    }

    fun return_prize_nfts_to_admin(
        resource_signer: &signer,
        prize: &mut Prize,
        admin_addr: address,
        claimable_v1: &mut Table<address, vector<token::TokenId>>
    ) {
        while (!vector::is_empty(&prize.available_objects)) {
            let obj_addr = vector::pop_back(&mut prize.available_objects);
            let obj = object::address_to_object<token_v2::Token>(obj_addr);
            object::transfer(resource_signer, obj, admin_addr);
        };
        while (!vector::is_empty(&prize.available_v1_ids)) {
            let token_id = vector::pop_back(&mut prize.available_v1_ids);
            // V1 needs the receiver's TokenStore, so queue it: the admin may be a
            // multisig that never opted in, and a direct transfer would abort.
            if (!table::contains(claimable_v1, admin_addr)) {
                table::add(claimable_v1, admin_addr, vector::empty<token::TokenId>());
            };
            vector::push_back(table::borrow_mut(claimable_v1, admin_addr), token_id);
        };
    }

    /// Returns (index, total_weight, effective weights) so the caller can publish
    /// everything needed to recompute the pick.
    fun select_weighted_prize_index(prizes: &vector<Prize>, random_val: u256): (u64, u128, vector<u64>) {
        let len = vector::length(prizes);
        let weights = vector::empty<u64>();
        let total_weight: u128 = 0;
        let i = 0;
        while (i < len) {
            let w = vector::borrow(prizes, i).weight;
            let effective = if (w == 0) { 1 } else { w };
            vector::push_back(&mut weights, effective);
            total_weight = total_weight + (effective as u128);
            i = i + 1;
        };

        let target = ((random_val % (total_weight as u256)) as u128);
        let acc: u128 = 0;
        i = 0;
        while (i < len) {
            acc = acc + (*vector::borrow(&weights, i) as u128);
            if (target < acc) {
                return (i, total_weight, weights)
            };
            i = i + 1;
        };
        (len - 1, total_weight, weights)
    }

    /// Prize edits and withdrawals are blocked while a spin is waiting for dVRF,
    /// so the admin cannot change the outcome between the request and the callback.
    fun assert_settled() acquires WheelState {
        let state = borrow_global<WheelState>(@roulette_addr);
        assert!(state.pending_spin_count == 0, error::invalid_state(E_SPINS_PENDING));
    }

    fun refund_spin_fee(resource_signer: &signer, player: address, amount: u64) {
        if (amount > 0) {
            let coins = coin::withdraw<SupraCoin>(resource_signer, amount);
            primary_fungible_store::deposit(player, coin::coin_to_fungible_asset(coins));
        };
    }

    // ==================================================================================
    //                                   GAME LOGIC
    // ==================================================================================

    public entry fun spin_wheel(player: &signer) acquires WheelConfig, WheelState {
        let player_addr = signer::address_of(player);
        let config = borrow_global<WheelConfig>(@roulette_addr);
        let state = borrow_global_mut<WheelState>(@roulette_addr);

        assert!(!config.is_paused, error::invalid_state(E_GAME_PAUSED));
        assert!(vector::length(&state.prizes) > 0, error::invalid_state(E_NO_PRIZES));

        let resource_addr = account::get_signer_capability_address(&state.treasury_cap);
        if (config.spin_fee > 0) {
            let coins = coin::withdraw<SupraCoin>(player, config.spin_fee);
            coin::deposit(resource_addr, coins);
            state.reserved_spin_fees = state.reserved_spin_fees + config.spin_fee;
        };

        if (table::contains(&state.player_active_nonces, player_addr)) {
            assert!(
                vector::length(table::borrow(&state.player_active_nonces, player_addr)) < MAX_PENDING_SPINS_PER_PLAYER,
                error::invalid_state(E_TOO_MANY_PENDING)
            );
        };

        let nonce = dvrf_manager::request_randomness<WheelClient>(
            &state.vrf_permit,
            string::utf8(b"fulfill_randomness")
        );

        table::add(&mut state.pending_spins, nonce, PendingSpin {
            player: player_addr,
            fee_paid: config.spin_fee,
            timestamp: timestamp::now_seconds(),
        });
        state.pending_spin_count = state.pending_spin_count + 1;
        if (table::contains(&state.last_nonce, player_addr)) {
            *table::borrow_mut(&mut state.last_nonce, player_addr) = nonce;
        } else {
            table::add(&mut state.last_nonce, player_addr, nonce);
        };

        if (!table::contains(&state.player_active_nonces, player_addr)) {
            table::add(&mut state.player_active_nonces, player_addr, vector::empty<u64>());
        };
        vector::push_back(table::borrow_mut(&mut state.player_active_nonces, player_addr), nonce);

        event::emit_event(&mut state.spin_events, SpinEvent {
            player: player_addr,
            nonce,
            fee: config.spin_fee,
        });
    }

    public entry fun fulfill_randomness(
        nonce: u64,
        message: vector<u8>,
        signature: vector<u8>,
        caller_address: address,
        rng_count: u8,
        client_seed: u64
    ) acquires WheelConfig, WheelState {
        let verified = dvrf_manager::verify_supra_callback<WheelClient>(
            nonce,
            message,
            signature,
            caller_address,
            rng_count,
            client_seed
        );
        let random_val = *vector::borrow(&verified, 0);

        let state = borrow_global_mut<WheelState>(@roulette_addr);
        let config = borrow_global<WheelConfig>(@roulette_addr);

        if (!table::contains(&state.pending_spins, nonce)) return;

        let pending_spin = table::remove(&mut state.pending_spins, nonce);
        if (state.pending_spin_count > 0) {
            state.pending_spin_count = state.pending_spin_count - 1;
        };
        if (state.reserved_spin_fees >= pending_spin.fee_paid) {
            state.reserved_spin_fees = state.reserved_spin_fees - pending_spin.fee_paid;
        } else {
            state.reserved_spin_fees = 0;
        };
        remove_active_nonce(&mut state.player_active_nonces, pending_spin.player, nonce);

        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        let resource_addr = signer::address_of(&resource_signer);

        let prize_count = vector::length(&state.prizes);
        if (prize_count == 0) {
            refund_spin_fee(&resource_signer, pending_spin.player, pending_spin.fee_paid);
            event::emit_event(&mut state.refund_events, RefundEvent {
                player: pending_spin.player,
                nonce,
                reason: string::utf8(b"NO_PRIZES"),
                amount: pending_spin.fee_paid,
            });
            return
        };

        let (winning_index, total_weight, weights) = select_weighted_prize_index(&state.prizes, random_val);
        let reserved_fees = state.reserved_spin_fees;

        let won_v1_token: Option<token::TokenId> = option::none();
        let frozen_fa: Option<ClaimableFA> = option::none();
        let (success_payment, should_remove, amount_won, prize_desc) = {
            let prize = vector::borrow_mut(&mut state.prizes, winning_index);
            let current_amount = prize.reward_amount;
            let current_desc = prize.description;
            let local_success = false;
            let local_remove = false;

            if (prize.prize_type == PRIZE_TYPE_FA) {
                if (option::is_some(&prize.object_address) && prize.stock > 0) {
                    let asset_addr = *option::borrow(&prize.object_address);
                    let avail = available_fa_for_prizes(resource_addr, asset_addr, reserved_fees);
                    if (avail >= current_amount) {
                        let asset_obj = object::address_to_object<Metadata>(asset_addr);
                        if (primary_fungible_store::is_frozen(pending_spin.player, asset_obj)) {
                            // Frozen player: queue the win instead of aborting the callback.
                            frozen_fa = option::some(ClaimableFA { asset: asset_addr, amount: current_amount });
                        } else {
                            let treasury_store = primary_fungible_store::primary_store(resource_addr, asset_obj);
                            let prize_assets = dispatchable_fungible_asset::withdraw(
                                &resource_signer,
                                treasury_store,
                                current_amount
                            );
                            let player_store = primary_fungible_store::ensure_primary_store_exists(
                                pending_spin.player,
                                asset_obj
                            );
                            dispatchable_fungible_asset::deposit(player_store, prize_assets);
                        };

                        prize.stock = prize.stock - 1;
                        if (prize.stock == 0) {
                            local_remove = true;
                        };
                        local_success = true;
                    } else {
                        // Expel insolvent FA slot immediately so attackers cannot farm free re-rolls
                        local_remove = true;
                    };
                } else {
                    local_remove = true;
                };
            } else if (prize.prize_type == PRIZE_TYPE_NFT_V1) {
                if (!vector::is_empty(&prize.available_v1_ids)) {
                    let token_id = vector::pop_back(&mut prize.available_v1_ids);
                    // Pull-pattern: queue V1 prize for winner claim so missing opt-in never aborts VRF callback.
                    won_v1_token = option::some(token_id);
                    local_success = true;
                    if (vector::is_empty(&prize.available_v1_ids)) {
                        local_remove = true;
                    };
                } else {
                    local_remove = true;
                };
            } else if (prize.prize_type == PRIZE_TYPE_NFT_V2) {
                if (!vector::is_empty(&prize.available_objects)) {
                    let obj_addr = vector::pop_back(&mut prize.available_objects);
                    let obj = object::address_to_object<token_v2::Token>(obj_addr);
                    object::transfer(&resource_signer, obj, pending_spin.player);
                    local_success = true;
                    if (vector::is_empty(&prize.available_objects)) {
                        local_remove = true;
                    };
                } else {
                    local_remove = true;
                };
            };

            (local_success, local_remove, current_amount, current_desc)
        };

        if (option::is_some(&won_v1_token)) {
            let tid = option::extract(&mut won_v1_token);
            // Opted-in winners get the token now; everyone else claims it later.
            if (token::get_direct_transfer(pending_spin.player)) {
                let v1_token = token::withdraw_token(&resource_signer, tid, 1);
                token::direct_deposit_with_opt_in(pending_spin.player, v1_token);
            } else {
                if (!table::contains(&state.claimable_v1_prizes, pending_spin.player)) {
                    table::add(&mut state.claimable_v1_prizes, pending_spin.player, vector::empty<token::TokenId>());
                };
                vector::push_back(table::borrow_mut(&mut state.claimable_v1_prizes, pending_spin.player), tid);
            };
        };

        if (option::is_some(&frozen_fa)) {
            let entry = option::extract(&mut frozen_fa);
            if (!table::contains(&state.claimable_fa_prizes, pending_spin.player)) {
                table::add(&mut state.claimable_fa_prizes, pending_spin.player, vector::empty<ClaimableFA>());
            };
            vector::push_back(table::borrow_mut(&mut state.claimable_fa_prizes, pending_spin.player), entry);
            let queued = if (table::contains(&state.queued_fa_total, entry.asset)) {
                *table::borrow(&state.queued_fa_total, entry.asset)
            } else {
                0
            };
            if (table::contains(&state.queued_fa_total, entry.asset)) {
                *table::borrow_mut(&mut state.queued_fa_total, entry.asset) = queued + (entry.amount as u128);
            } else {
                table::add(&mut state.queued_fa_total, entry.asset, queued + (entry.amount as u128));
            };
        };

        if (should_remove) {
            let _ = vector::swap_remove(&mut state.prizes, winning_index);
        };

        if (success_payment) {
            event::emit_event(&mut state.win_events, WinEvent {
                player: pending_spin.player,
                nonce,
                prize_desc,
                amount: amount_won,
                random_number: random_val,
                winning_index,
                total_weight,
                weights,
            });

            if (pending_spin.fee_paid > 0) {
                let fee_coins = coin::withdraw<SupraCoin>(&resource_signer, pending_spin.fee_paid);
                primary_fungible_store::deposit(config.fee_recipient, coin::coin_to_fungible_asset(fee_coins));
            };

            table::add(&mut state.completed_spins, nonce, SpinResult {
                nonce,
                player: pending_spin.player,
                is_win: true,
                prize_description: prize_desc,
                amount_won,
                timestamp: timestamp::now_seconds(),
            });
        } else {
            refund_spin_fee(&resource_signer, pending_spin.player, pending_spin.fee_paid);
            event::emit_event(&mut state.refund_events, RefundEvent {
                player: pending_spin.player,
                nonce,
                reason: string::utf8(b"PAYMENT_ERROR"),
                amount: pending_spin.fee_paid,
            });

            table::add(&mut state.completed_spins, nonce, SpinResult {
                nonce,
                player: pending_spin.player,
                is_win: false,
                prize_description: string::utf8(b"PAYMENT_ERROR"),
                amount_won: 0,
                timestamp: timestamp::now_seconds(),
            });
        };
    }

    public entry fun claim_refunds(player: &signer) acquires WheelConfig, WheelState {
        let player_addr = signer::address_of(player);
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        if (!table::contains(&state.player_active_nonces, player_addr)) {
            return
        };

        let config = borrow_global<WheelConfig>(@roulette_addr);
        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        let nonces = table::borrow_mut(&mut state.player_active_nonces, player_addr);

        let now = timestamp::now_seconds();
        let timeout = config.refund_timeout_seconds;

        let i = vector::length(nonces);
        while (i > 0) {
            i = i - 1;
            let nonce = *vector::borrow(nonces, i);
            if (table::contains(&state.pending_spins, nonce)) {
                let pending = table::borrow(&state.pending_spins, nonce);
                if (now > pending.timestamp + timeout) {
                    let fee_paid = pending.fee_paid;
                    if (state.reserved_spin_fees >= fee_paid) {
                        state.reserved_spin_fees = state.reserved_spin_fees - fee_paid;
                    } else {
                        state.reserved_spin_fees = 0;
                    };
                    refund_spin_fee(&resource_signer, player_addr, fee_paid);
                    event::emit_event(&mut state.refund_events, RefundEvent {
                        player: player_addr,
                        nonce,
                        reason: string::utf8(b"VRF_TIMEOUT"),
                        amount: fee_paid,
                    });
                    table::remove(&mut state.pending_spins, nonce);
                    if (state.pending_spin_count > 0) {
                        state.pending_spin_count = state.pending_spin_count - 1;
                    };
                    vector::remove(nonces, i);
                };
            } else {
                vector::remove(nonces, i);
            };
        };

        if (vector::is_empty(nonces)) {
            table::remove(&mut state.player_active_nonces, player_addr);
        };
    }

    /// Claims all won Legacy NFT (V1) prizes using the winner's signer (no opt_in_direct_transfer needed).
    public entry fun claim_v1_prizes(player: &signer) acquires WheelState {
        let player_addr = signer::address_of(player);
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        if (!table::contains(&state.claimable_v1_prizes, player_addr)) {
            return
        };

        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        let ids = table::remove(&mut state.claimable_v1_prizes, player_addr);
        while (!vector::is_empty(&ids)) {
            let token_id = vector::pop_back(&mut ids);
            let v1_token = token::withdraw_token(&resource_signer, token_id, 1);
            token::deposit_token(player, v1_token);
            event::emit_event(&mut state.v1_claimed_events, V1ClaimedEvent {
                player: player_addr,
                token_id,
            });
        };
    }

    /// Pays queued FA wins (the player was frozen when the callback ran).
    public entry fun claim_fa_prizes(player: &signer) acquires WheelState {
        let player_addr = signer::address_of(player);
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        if (!table::contains(&state.claimable_fa_prizes, player_addr)) {
            return
        };

        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        let resource_addr = signer::address_of(&resource_signer);
        let list = table::remove(&mut state.claimable_fa_prizes, player_addr);
        while (!vector::is_empty(&list)) {
            let entry = vector::pop_back(&mut list);
            let asset_obj = object::address_to_object<Metadata>(entry.asset);
            assert!(!primary_fungible_store::is_frozen(player_addr, asset_obj), error::invalid_state(E_PLAYER_FROZEN));
            let treasury_store = primary_fungible_store::primary_store(resource_addr, asset_obj);
            let assets = dispatchable_fungible_asset::withdraw(&resource_signer, treasury_store, entry.amount);
            let player_store = primary_fungible_store::ensure_primary_store_exists(player_addr, asset_obj);
            dispatchable_fungible_asset::deposit(player_store, assets);
            if (table::contains(&state.queued_fa_total, entry.asset)) {
                let cur = *table::borrow(&state.queued_fa_total, entry.asset);
                let left = if (cur > (entry.amount as u128)) { cur - (entry.amount as u128) } else { 0 };
                *table::borrow_mut(&mut state.queued_fa_total, entry.asset) = left;
            };
        };
    }

    // ==================================================================================
    //                                DONATIONS & ADMIN
    // ==================================================================================

    public entry fun donate_coin_to_pool<CoinType>(donor: &signer, amount: u64) acquires WheelState {
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));
        let state = borrow_global<WheelState>(@roulette_addr);
        let resource_addr = account::get_signer_capability_address(&state.treasury_cap);
        let coins = coin::withdraw<CoinType>(donor, amount);
        let fa = coin::coin_to_fungible_asset(coins);
        primary_fungible_store::deposit(resource_addr, fa);
    }

    public entry fun donate_fa_to_pool(donor: &signer, asset_address: address, amount: u64) acquires WheelState {
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));
        let state = borrow_global<WheelState>(@roulette_addr);
        let treasury_addr = account::get_signer_capability_address(&state.treasury_cap);
        let asset_obj = object::address_to_object<Metadata>(asset_address);
        let donor_store = primary_fungible_store::primary_store(signer::address_of(donor), asset_obj);
        let assets = dispatchable_fungible_asset::withdraw(donor, donor_store, amount);
        let treasury_store = primary_fungible_store::ensure_primary_store_exists(treasury_addr, asset_obj);
        dispatchable_fungible_asset::deposit(treasury_store, assets);
    }

    public entry fun define_fa_prize(
        admin: &signer,
        asset: address,
        amount: u64,
        stock: u64,
        desc: String,
        url: String
    ) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));
        assert!(stock > 0, error::invalid_argument(E_INVALID_STOCK));
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        let resource_addr = account::get_signer_capability_address(&state.treasury_cap);
        let required = ((amount as u128) * (stock as u128));
        let committed = committed_fa_prizes(&state.prizes, asset);
        assert!(
            (available_fa_for_prizes(resource_addr, asset, state.reserved_spin_fees) as u128) >= committed + queued_fa(&state.queued_fa_total, asset) + required,
            error::invalid_state(E_INSUFFICIENT_TREASURY)
        );

        vector::push_back(&mut state.prizes, Prize {
            prize_type: PRIZE_TYPE_FA,
            reward_amount: amount,
            stock,
            weight: 1,
            object_address: option::some(asset),
            available_objects: vector::empty(),
            available_v1_ids: vector::empty(),
            description: desc,
            icon_url: url,
        });
    }

    public entry fun define_coin_prize_by_type<CoinType>(
        admin: &signer,
        amount: u64,
        stock: u64,
        desc: String,
        url: String
    ) acquires WheelConfig, WheelState {
        let opt_meta = coin::paired_metadata<CoinType>();
        assert!(option::is_some(&opt_meta), error::invalid_argument(E_COIN_NOT_PAIRED));
        let metadata = option::extract(&mut opt_meta);
        define_fa_prize(admin, object::object_address(&metadata), amount, stock, desc, url);
    }

    public entry fun add_v1_collection_prize(
        admin: &signer,
        creator: address,
        collection: String,
        names: vector<String>,
        prop_ver: u64,
        desc: String,
        url: String
    ) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        let len = vector::length(&names);
        assert!(len > 0, error::invalid_argument(E_NO_PRIZES));

        let state = borrow_global_mut<WheelState>(@roulette_addr);
        let resource_addr = account::get_signer_capability_address(&state.treasury_cap);

        let collected_ids = vector::empty<token::TokenId>();
        let i = 0;
        while (i < len) {
            let name = *vector::borrow(&names, i);
            let token_id = token::create_token_id_raw(creator, collection, name, prop_ver);
            token::transfer(admin, token_id, resource_addr, 1);
            vector::push_back(&mut collected_ids, token_id);
            i = i + 1;
        };

        vector::push_back(&mut state.prizes, Prize {
            prize_type: PRIZE_TYPE_NFT_V1,
            reward_amount: 1,
            stock: len,
            weight: 1,
            object_address: option::none(),
            available_objects: vector::empty(),
            available_v1_ids: collected_ids,
            description: desc,
            icon_url: url,
        });
    }

    public entry fun add_v2_collection_prize(
        admin: &signer,
        obj_addrs: vector<address>,
        desc: String,
        url: String
    ) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        let len = vector::length(&obj_addrs);
        assert!(len > 0, error::invalid_argument(E_NO_PRIZES));
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        let resource_addr = account::get_signer_capability_address(&state.treasury_cap);

        let i = 0;
        while (i < len) {
            let obj_addr = *vector::borrow(&obj_addrs, i);
            let obj = object::address_to_object<token_v2::Token>(obj_addr);
            object::transfer(admin, obj, resource_addr);
            i = i + 1;
        };

        vector::push_back(&mut state.prizes, Prize {
            prize_type: PRIZE_TYPE_NFT_V2,
            reward_amount: 1,
            stock: len,
            weight: 1,
            object_address: option::none(),
            available_objects: obj_addrs,
            available_v1_ids: vector::empty(),
            description: desc,
            icon_url: url,
        });
    }

    public entry fun clear_all_prizes(admin: &signer) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        while (!vector::is_empty(&state.prizes)) {
            let p = vector::pop_back(&mut state.prizes);
            return_prize_nfts_to_admin(&resource_signer, &mut p, config.admin, &mut state.claimable_v1_prizes);
        };
    }

    public entry fun remove_prize_by_index(admin: &signer, index: u64) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        assert!(index < vector::length(&state.prizes), error::invalid_argument(E_INVALID_INDEX));
        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        let p = vector::swap_remove(&mut state.prizes, index);
        return_prize_nfts_to_admin(&resource_signer, &mut p, config.admin, &mut state.claimable_v1_prizes);
    }

    public entry fun update_prize_stock(admin: &signer, index: u64, new_stock: u64) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        assert!(new_stock > 0, error::invalid_argument(E_INVALID_STOCK));
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        assert!(index < vector::length(&state.prizes), error::invalid_argument(E_INVALID_INDEX));
        {
            let p = vector::borrow(&state.prizes, index);
            assert!(p.prize_type == PRIZE_TYPE_FA, error::invalid_argument(E_NOT_FA_PRIZE));
            if (option::is_some(&p.object_address)) {
                let asset_addr = *option::borrow(&p.object_address);
                let reward = p.reward_amount;
                let committed = committed_fa_prizes(&state.prizes, asset_addr);
                let others = committed - ((reward as u128) * (p.stock as u128));
                let resource_addr = account::get_signer_capability_address(&state.treasury_cap);
                let available = available_fa_for_prizes(resource_addr, asset_addr, state.reserved_spin_fees);
                assert!(
                    (available as u128) >= others + queued_fa(&state.queued_fa_total, asset_addr) + ((reward as u128) * (new_stock as u128)),
                    error::invalid_state(E_INSUFFICIENT_TREASURY)
                );
            };
        };
        vector::borrow_mut(&mut state.prizes, index).stock = new_stock;
    }

    public entry fun update_prize_weight(admin: &signer, index: u64, new_weight: u64) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        assert!(new_weight > 0, error::invalid_argument(E_INVALID_WEIGHT));
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        assert!(index < vector::length(&state.prizes), error::invalid_argument(E_INVALID_INDEX));
        vector::borrow_mut(&mut state.prizes, index).weight = new_weight;
    }

    public entry fun withdraw_token_v1(
        admin: &signer,
        creator: address,
        collection: String,
        name: String,
        prop_ver: u64
    ) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        let token_id = token::create_token_id_raw(creator, collection, name, prop_ver);

        // Remove from active prize inventory if present; abort if not in active prizes (prevents withdrawing won/claimable NFTs).
        let found_in_prizes = false;
        let i = vector::length(&state.prizes);
        while (i > 0) {
            i = i - 1;
            let p = vector::borrow_mut(&mut state.prizes, i);
            let (found, idx) = vector::index_of(&p.available_v1_ids, &token_id);
            if (found) {
                found_in_prizes = true;
                vector::swap_remove(&mut p.available_v1_ids, idx);
                p.stock = vector::length(&p.available_v1_ids);
                if (vector::is_empty(&p.available_v1_ids)) {
                    vector::swap_remove(&mut state.prizes, i);
                };
            };
        };
        assert!(found_in_prizes, error::invalid_argument(E_INVALID_INDEX));

        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        let v1_token = token::withdraw_token(&resource_signer, token_id, 1);
        token::deposit_token(admin, v1_token);
    }

    public entry fun withdraw_token_v2(admin: &signer, object_addr: address) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        let state = borrow_global_mut<WheelState>(@roulette_addr);

        // Remove from prize inventory if present so VRF never picks an already-withdrawn NFT.
        let i = vector::length(&state.prizes);
        while (i > 0) {
            i = i - 1;
            let p = vector::borrow_mut(&mut state.prizes, i);
            let (found, idx) = vector::index_of(&p.available_objects, &object_addr);
            if (found) {
                vector::swap_remove(&mut p.available_objects, idx);
                p.stock = vector::length(&p.available_objects);
                if (vector::is_empty(&p.available_objects)) {
                    vector::swap_remove(&mut state.prizes, i);
                };
            };
        };

        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        let obj = object::address_to_object<token_v2::Token>(object_addr);
        object::transfer(&resource_signer, obj, config.admin);
    }

    public entry fun admin_withdraw_coin<CoinType>(admin: &signer, amount: u64) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));
        let state = borrow_global<WheelState>(@roulette_addr);
        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        let resource_addr = signer::address_of(&resource_signer);

        let opt_meta = coin::paired_metadata<CoinType>();
        if (option::is_some(&opt_meta)) {
            let asset_addr = object::object_address(option::borrow(&opt_meta));
            let committed = committed_fa_prizes(&state.prizes, asset_addr);
            assert!(
                (available_fa_for_prizes(resource_addr, asset_addr, state.reserved_spin_fees) as u128)
                    >= committed + queued_fa(&state.queued_fa_total, asset_addr) + (amount as u128),
                error::invalid_state(E_INSUFFICIENT_TREASURY)
            );
        };

        let coins = coin::withdraw<CoinType>(&resource_signer, amount);
        primary_fungible_store::deposit(config.admin, coin::coin_to_fungible_asset(coins));
    }

    public entry fun withdraw_fungible_asset(
        admin: &signer,
        asset_address: address,
        amount: u64
    ) acquires WheelConfig, WheelState {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert_settled();
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));
        let state = borrow_global<WheelState>(@roulette_addr);
        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        let asset_metadata = object::address_to_object<Metadata>(asset_address);
        let resource_addr = signer::address_of(&resource_signer);
        assert!(
            (available_fa_for_prizes(resource_addr, asset_address, state.reserved_spin_fees) as u128)
                >= committed_fa_prizes(&state.prizes, asset_address) + queued_fa(&state.queued_fa_total, asset_address) + (amount as u128),
            error::invalid_state(E_INSUFFICIENT_TREASURY)
        );
        let treasury_store = primary_fungible_store::primary_store(resource_addr, asset_metadata);
        let assets = dispatchable_fungible_asset::withdraw(&resource_signer, treasury_store, amount);
        let admin_store = primary_fungible_store::ensure_primary_store_exists(config.admin, asset_metadata);
        dispatchable_fungible_asset::deposit(admin_store, assets);
    }

    public entry fun clean_history(admin: &signer, nonces_to_remove: vector<u64>) acquires WheelState, WheelConfig {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        let state = borrow_global_mut<WheelState>(@roulette_addr);
        let i = 0;
        let len = vector::length(&nonces_to_remove);
        while (i < len) {
            let nonce = *vector::borrow(&nonces_to_remove, i);
            if (table::contains(&state.completed_spins, nonce)) {
                table::remove(&mut state.completed_spins, nonce);
            };
            i = i + 1;
        };
    }

    public entry fun transfer_admin(admin: &signer, new_admin: address) acquires WheelConfig {
        let config = borrow_global_mut<WheelConfig>(@roulette_addr);
        let old_admin = config.admin;
        assert!(signer::address_of(admin) == old_admin, error::permission_denied(E_NOT_ADMIN));
        assert!(new_admin != @0x0, error::invalid_argument(E_ZERO_ADDRESS));
        assert!(new_admin != @roulette_addr, error::invalid_argument(E_SELF_ADMIN));
        assert!(new_admin != old_admin, error::invalid_argument(E_SAME_ADMIN));
        config.pending_admin = new_admin;
    }

    public entry fun accept_admin(new_admin: &signer) acquires WheelConfig {
        let config = borrow_global_mut<WheelConfig>(@roulette_addr);
        let caller = signer::address_of(new_admin);
        assert!(config.pending_admin != @0x0 && caller == config.pending_admin, error::permission_denied(E_NOT_PENDING_ADMIN));
        config.admin = caller;
        config.pending_admin = @0x0;
    }

    public entry fun set_config(
        admin: &signer,
        new_fee: u64,
        new_recipient: address,
        is_paused: bool
    ) acquires WheelConfig {
        let config = borrow_global_mut<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(new_recipient != @0x0, error::invalid_argument(E_ZERO_ADDRESS));
        config.spin_fee = new_fee;
        config.fee_recipient = new_recipient;
        config.is_paused = is_paused;
    }

    public entry fun set_refund_timeout(admin: &signer, timeout_seconds: u64) acquires WheelConfig {
        let config = borrow_global_mut<WheelConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(timeout_seconds >= MIN_REFUND_TIMEOUT_SECONDS, error::invalid_argument(E_INVALID_TIMEOUT));
        config.refund_timeout_seconds = timeout_seconds;
    }

    // ==================================================================================
    //                                   VIEW FUNCTIONS
    // ==================================================================================

    #[view]
    public fun get_prizes(): vector<PrizeInfo> acquires WheelState {
        let state = borrow_global<WheelState>(@roulette_addr);
        let prizes = &state.prizes;
        let results = vector::empty<PrizeInfo>();
        let i = 0;
        let len = vector::length(prizes);
        while (i < len) {
            let p = vector::borrow(prizes, i);
            let decimals_val: u8 = 0;
            let symbol_str = string::utf8(b"NFT");
            let name_str = p.description;
            let type_label_str = string::utf8(b"Unknown");
            let asset_addr_str = string::utf8(b"N/A");

            let current_stock = if (p.prize_type == PRIZE_TYPE_NFT_V1) {
                vector::length(&p.available_v1_ids)
            } else if (p.prize_type == PRIZE_TYPE_NFT_V2) {
                vector::length(&p.available_objects)
            } else {
                p.stock
            };

            if (p.prize_type == PRIZE_TYPE_FA) {
                type_label_str = string::utf8(b"Fungible Asset");
                if (option::is_some(&p.object_address)) {
                    let addr = *option::borrow(&p.object_address);
                    asset_addr_str = string::utf8(b"FA_OBJECT");
                    let metadata_obj = object::address_to_object<Metadata>(addr);
                    symbol_str = fungible_asset::symbol(metadata_obj);
                    name_str = fungible_asset::name(metadata_obj);
                    decimals_val = fungible_asset::decimals(metadata_obj);
                };
            } else if (p.prize_type == PRIZE_TYPE_NFT_V1) {
                type_label_str = string::utf8(b"Legacy NFT Collection (V1)");
                asset_addr_str = string::utf8(b"POOL_V1");
            } else if (p.prize_type == PRIZE_TYPE_NFT_V2) {
                type_label_str = string::utf8(b"Digital Asset Collection (V2)");
                asset_addr_str = string::utf8(b"POOL_V2");
            };

            vector::push_back(&mut results, PrizeInfo {
                prize_index: i,
                prize_type_id: p.prize_type,
                type_label: type_label_str,
                token_name: name_str,
                token_symbol: symbol_str,
                reward_amount: p.reward_amount,
                decimals: decimals_val,
                stock: current_stock,
                weight: p.weight,
                description: p.description,
                asset_address: asset_addr_str,
                icon_url: p.icon_url,
            });
            i = i + 1;
        };
        results
    }

    #[view]
    public fun get_spin_fee(): u64 acquires WheelConfig {
        borrow_global<WheelConfig>(@roulette_addr).spin_fee
    }

    #[view]
    public fun get_game_config(): (u64, bool, address, address) acquires WheelConfig {
        let config = borrow_global<WheelConfig>(@roulette_addr);
        (config.spin_fee, config.is_paused, config.admin, config.fee_recipient)
    }

    #[view]
    public fun get_spin_result(nonce: u64): Option<SpinResult> acquires WheelState {
        let state = borrow_global<WheelState>(@roulette_addr);
        if (table::contains(&state.completed_spins, nonce)) {
            option::some(*table::borrow(&state.completed_spins, nonce))
        } else {
            option::none()
        }
    }

    #[view]
    public fun get_last_pending_nonce(player_addr: address): Option<u64> acquires WheelState {
        let state = borrow_global<WheelState>(@roulette_addr);
        if (table::contains(&state.player_active_nonces, player_addr)) {
            let nonces = table::borrow(&state.player_active_nonces, player_addr);
            if (!vector::is_empty(nonces)) {
                option::some(*vector::borrow(nonces, vector::length(nonces) - 1))
            } else {
                option::none()
            }
        } else {
            option::none()
        }
    }

    /// Last nonce requested by this player (pending or already resolved).
    #[view]
    public fun get_last_spin_nonce(player_addr: address): Option<u64> acquires WheelState {
        let state = borrow_global<WheelState>(@roulette_addr);
        if (table::contains(&state.last_nonce, player_addr)) {
            option::some(*table::borrow(&state.last_nonce, player_addr))
        } else {
            option::none()
        }
    }

    #[view]
    public fun get_treasury_address(): address acquires WheelState {
        let state = borrow_global<WheelState>(@roulette_addr);
        account::get_signer_capability_address(&state.treasury_cap)
    }

    #[view]
    public fun get_pending_spin_info(nonce: u64): Option<PendingSpin> acquires WheelState {
        let state = borrow_global<WheelState>(@roulette_addr);
        if (table::contains(&state.pending_spins, nonce)) {
            option::some(*table::borrow(&state.pending_spins, nonce))
        } else {
            option::none()
        }
    }

    #[view]
    public fun get_all_active_nonces_for_player(player_addr: address): vector<u64> acquires WheelState {
        let state = borrow_global<WheelState>(@roulette_addr);
        if (table::contains(&state.player_active_nonces, player_addr)) {
            *table::borrow(&state.player_active_nonces, player_addr)
        } else {
            vector::empty()
        }
    }

    #[view]
    public fun get_claimable_v1_prizes(player_addr: address): vector<token::TokenId> acquires WheelState {
        let state = borrow_global<WheelState>(@roulette_addr);
        if (table::contains(&state.claimable_v1_prizes, player_addr)) {
            *table::borrow(&state.claimable_v1_prizes, player_addr)
        } else {
            vector::empty()
        }
    }
}
