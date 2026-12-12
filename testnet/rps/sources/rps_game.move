module rps_addr::rps_game {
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
    use supra_framework::fungible_asset::{Self, FungibleAsset, Metadata};
    use supra_framework::object::{Self, Object};
    use supra_framework::primary_fungible_store;
    use supra_framework::timestamp;

    use supra_addr::deposit::SupraVRFPermit;
    use game_addr::dvrf_manager;

    // === Moves & Outcomes ===
    const ROCK: u8 = 0;
    const PAPER: u8 = 1;
    const SCISSORS: u8 = 2;

    const DRAW: u8 = 0;
    const WIN: u8 = 1;
    const LOSE: u8 = 2;

    const BPS_DENOMINATOR: u64 = 10_000;
    const MAX_FEE_BPS: u16 = 2_000; // 20% safety cap
    const MAX_BET_CAP_BPS: u16 = 5_000; // 50% max of free balance (2x payout <= 100%)
    const DEFAULT_FEE_BPS: u16 = 100; // 1%
    const DEFAULT_MAX_BET_BPS: u16 = 500; // 5% of free balance
    const SECONDS_PER_MONTH: u64 = 2_592_000; // 30 days
    const MIN_REFUND_TIMEOUT_SECONDS: u64 = 600;
    const MAX_PENDING_GAMES_PER_PLAYER: u64 = 16;

    // === Errors ===
    const E_NOT_ADMIN: u64 = 1;
    const E_INVALID_MOVE: u64 = 2;
    const E_BET_IS_ZERO: u64 = 3;
    const E_BET_TOO_LOW: u64 = 4;
    const E_BET_TOO_HIGH: u64 = 5;
    const E_INSUFFICIENT_TREASURY_FUNDS: u64 = 6;
    const E_UNEXPECTED_RNG_COUNT: u64 = 8;
    const E_INVALID_FEE_BPS: u64 = 9;
    const E_INVALID_BET_LIMITS: u64 = 10;
    const E_POOL_NOT_FOUND: u64 = 11;
    const E_POOL_DISABLED: u64 = 12;
    const E_GAME_PAUSED: u64 = 13;
    const E_COIN_NOT_PAIRED: u64 = 14;
    const E_ZERO_ADDRESS: u64 = 15;
    const E_SAME_ADMIN: u64 = 16;
    const E_SELF_ADMIN: u64 = 17;
    const E_ZERO_AMOUNT: u64 = 18;
    const E_INVALID_TIMEOUT: u64 = 19;
    const E_INVALID_MAX_BET_BPS: u64 = 20;
    const E_NOT_PENDING_ADMIN: u64 = 21;
    const E_TOO_MANY_PENDING: u64 = 22;
    const E_LIABILITY_UNDERFLOW: u64 = 23;

    // === VRF Client Marker ===
    struct RpsClient has store {}

    // === Resources ===
    struct TreasuryInfo has key {
        treasury_signer_cap: SignerCapability,
        vrf_permit: SupraVRFPermit<RpsClient>,
    }

    struct GlobalConfig has key {
        admin: address,
        pending_admin: address,
        fee_address: address,
        is_paused: bool,
        season_start_timestamp: u64,
        refund_timeout_seconds: u64,
        default_fee_bps: u16,
        default_max_bet_bps: u16,
    }

    struct PoolConfig has store, copy, drop {
        enabled: bool,
        fee_bps: u16,
        min_bet_amount: u64,
        max_bet_amount: u64, // 0 = dynamic cap via default_max_bet_bps
        reserved_liability: u64,
    }

    struct PoolRegistry has key {
        pools: Table<address, PoolConfig>,
        asset_list: vector<address>,
    }

    struct PoolView has store, copy, drop {
        asset_address: address,
        symbol: String,
        name: String,
        decimals: u8,
        enabled: bool,
        fee_bps: u16,
        min_bet_amount: u64,
        max_bet_amount: u64,
        effective_max_bet: u64,
        treasury_balance: u64,
        available_balance: u64,
    }

    struct PendingGame has store, copy, drop {
        player: address,
        player_move: u8,
        asset_address: address,
        bet_amount_effective: u64,
        fee_amount: u64,
        timestamp: u64,
    }

    struct UnclaimedPayout has store, copy, drop {
        asset_address: address,
        amount: u64,
    }

    struct GameResult has copy, drop, store {
        nonce: u64,
        player: address,
        player_move: u8,
        house_move: u8,
        bet_amount_effective: u64,
        outcome: u8,
        payout_amount: u64,
        asset_address: address,
        token_symbol: String,
        season: u64,
        random_value_used: u256,
    }

    struct GameStartedEvent has copy, drop, store {
        nonce: u64,
        player: address,
        player_move: u8,
        bet_amount: u64,
        asset_address: address,
    }

    struct RefundClaimedEvent has copy, drop, store {
        player: address,
        nonce: u64,
        refund_amount: u64,
        asset_address: address,
    }

    struct PoolConfiguredEvent has copy, drop, store {
        asset_address: address,
        enabled: bool,
        fee_bps: u16,
        min_bet_amount: u64,
        max_bet_amount: u64,
    }

    struct TreasuryUpdateEvent has copy, drop, store {
        is_deposit: bool,
        amount: u64,
        asset_address: address,
    }

    struct GameLedger has key {
        pending_games: Table<u64, PendingGame>,
        completed_games: Table<u64, GameResult>,
        player_pending_nonces: Table<address, vector<u64>>,
        unclaimed_payouts: Table<address, vector<UnclaimedPayout>>,
        game_started_events: EventHandle<GameStartedEvent>,
        game_result_events: EventHandle<GameResult>,
        refund_claimed_events: EventHandle<RefundClaimedEvent>,
        pool_configured_events: EventHandle<PoolConfiguredEvent>,
        treasury_update_events: EventHandle<TreasuryUpdateEvent>,
    }

    // === Initialization ===
    fun init_module(package_signer: &signer) {
        let (_, treasury_signer_cap) = account::create_resource_account(
            package_signer,
            b"rps_treasury_v3"
        );
        let vrf_permit = dvrf_manager::register_game_with_config<RpsClient>(package_signer, 1, 0, 1);

        move_to(package_signer, TreasuryInfo {
            treasury_signer_cap,
            vrf_permit,
        });

        move_to(package_signer, GlobalConfig {
            admin: @FACTORY,
            pending_admin: @0x0,
            fee_address: @FACTORY,
            is_paused: false,
            season_start_timestamp: timestamp::now_seconds(),
            refund_timeout_seconds: 3600,
            default_fee_bps: DEFAULT_FEE_BPS,
            default_max_bet_bps: DEFAULT_MAX_BET_BPS,
        });

        move_to(package_signer, PoolRegistry {
            pools: table::new(),
            asset_list: vector::empty(),
        });

        move_to(package_signer, GameLedger {
            pending_games: table::new(),
            completed_games: table::new(),
            player_pending_nonces: table::new(),
            unclaimed_payouts: table::new(),
            game_started_events: account::new_event_handle<GameStartedEvent>(package_signer),
            game_result_events: account::new_event_handle<GameResult>(package_signer),
            refund_claimed_events: account::new_event_handle<RefundClaimedEvent>(package_signer),
            pool_configured_events: account::new_event_handle<PoolConfiguredEvent>(package_signer),
            treasury_update_events: account::new_event_handle<TreasuryUpdateEvent>(package_signer),
        });
    }

    // === Internal Helpers ===
    fun pow10(exp: u8): u64 {
        let out: u64 = 1;
        let i: u8 = 0;
        while (i < exp && i < 18) {
            out = out * 10;
            i = i + 1;
        };
        out
    }

    fun payout_from_treasury(
        treasury_signer: &signer,
        treasury_addr: address,
        asset_obj: Object<Metadata>,
        recipient: address,
        amount: u64
    ) {
        let treasury_store = primary_fungible_store::primary_store(treasury_addr, asset_obj);
        let fa = dispatchable_fungible_asset::withdraw(treasury_signer, treasury_store, amount);
        let recipient_store = primary_fungible_store::ensure_primary_store_exists(recipient, asset_obj);
        dispatchable_fungible_asset::deposit(recipient_store, fa);
    }

    fun get_current_season(season_start_timestamp: u64): u64 {
        let current_time = timestamp::now_seconds();
        if (current_time < season_start_timestamp) {
            return 0
        };
        (current_time - season_start_timestamp) / SECONDS_PER_MONTH
    }

    fun determine_outcome(player_move: u8, house_move: u8): u8 {
        if (player_move == house_move) {
            DRAW
        } else if (
            (player_move == ROCK && house_move == SCISSORS) ||
            (player_move == PAPER && house_move == ROCK) ||
            (player_move == SCISSORS && house_move == PAPER)
        ) {
            WIN
        } else {
            LOSE
        }
    }

    fun paired_asset_address<CoinType>(): address {
        let opt = coin::paired_metadata<CoinType>();
        assert!(option::is_some(&opt), error::invalid_argument(E_COIN_NOT_PAIRED));
        let metadata = option::extract(&mut opt);
        object::object_address(&metadata)
    }

    fun compute_effective_max_bet(
        pool: &PoolConfig,
        treasury_balance: u64,
        default_max_bet_bps: u16
    ): (u64, u64) {
        let available_balance = if (treasury_balance > pool.reserved_liability) {
            treasury_balance - pool.reserved_liability
        } else {
            0
        };
        let dynamic_cap = ((((available_balance as u128) * (default_max_bet_bps as u128)) / (BPS_DENOMINATOR as u128)) as u64);

        let effective_max = if (pool.max_bet_amount > 0 && pool.max_bet_amount < dynamic_cap) {
            pool.max_bet_amount
        } else {
            dynamic_cap
        };

        (available_balance, effective_max)
    }

    fun release_liability(pools: &mut Table<address, PoolConfig>, asset_address: address, amount: u64) {
        if (table::contains(pools, asset_address)) {
            let pool = table::borrow_mut(pools, asset_address);
            // Fail stop: an underflow means the books are wrong and the pool can
            // no longer cover the bets it already accepted.
            assert!(pool.reserved_liability >= amount, error::internal(E_LIABILITY_UNDERFLOW));
            pool.reserved_liability = pool.reserved_liability - amount;
        };
    }

    fun record_unclaimed(
        unclaimed: &mut Table<address, vector<UnclaimedPayout>>,
        player: address,
        asset_address: address,
        amount: u64
    ) {
        if (!table::contains(unclaimed, player)) {
            table::add(unclaimed, player, vector::empty<UnclaimedPayout>());
        };
        let list = table::borrow_mut(unclaimed, player);
        let i = 0;
        let len = vector::length(list);
        while (i < len) {
            let entry = vector::borrow_mut(list, i);
            if (entry.asset_address == asset_address) {
                entry.amount = entry.amount + amount;
                return
            };
            i = i + 1;
        };
        vector::push_back(list, UnclaimedPayout { asset_address, amount });
    }

    fun remove_pending_nonce(
        player_pending_nonces: &mut Table<address, vector<u64>>,
        player_addr: address,
        nonce: u64
    ) {
        if (table::contains(player_pending_nonces, player_addr)) {
            let player_nonces = table::borrow_mut(player_pending_nonces, player_addr);
            let (found, index) = vector::index_of(player_nonces, &nonce);
            if (found) {
                vector::swap_remove(player_nonces, index);
                if (vector::is_empty(player_nonces)) {
                    table::remove(player_pending_nonces, player_addr);
                };
            };
        };
    }

    // === Game Flow ===

    /// Starts an RPS game using any legacy CoinType (SUPRA, SPIKE, etc.).
    public entry fun start_game<CoinType>(
        player: &signer,
        player_move: u8,
        bet_amount: u64
    ) acquires TreasuryInfo, GlobalConfig, PoolRegistry, GameLedger {
        let asset_address = paired_asset_address<CoinType>();
        let coins = coin::withdraw<CoinType>(player, bet_amount);
        let fa = coin::coin_to_fungible_asset(coins);
        start_game_internal(signer::address_of(player), player_move, asset_address, fa);
    }

    /// Starts an RPS game using any Fungible Asset metadata address.
    public entry fun start_game_fa(
        player: &signer,
        asset_address: address,
        player_move: u8,
        bet_amount: u64
    ) acquires TreasuryInfo, GlobalConfig, PoolRegistry, GameLedger {
        let player_addr = signer::address_of(player);
        let asset_obj = object::address_to_object<Metadata>(asset_address);
        let player_store = primary_fungible_store::primary_store(player_addr, asset_obj);
        let fa = dispatchable_fungible_asset::withdraw(player, player_store, bet_amount);
        start_game_internal(player_addr, player_move, asset_address, fa);
    }

    fun start_game_internal(
        player_addr: address,
        player_move: u8,
        asset_address: address,
        bet_fa: FungibleAsset
    ) acquires TreasuryInfo, GlobalConfig, PoolRegistry, GameLedger {
        assert!(
            player_move == ROCK || player_move == PAPER || player_move == SCISSORS,
            error::invalid_argument(E_INVALID_MOVE)
        );

        let bet_amount = fungible_asset::amount(&bet_fa);
        assert!(bet_amount > 0, error::invalid_argument(E_BET_IS_ZERO));

        let global_config = borrow_global<GlobalConfig>(@rps_addr);
        assert!(!global_config.is_paused, error::invalid_state(E_GAME_PAUSED));

        let registry = borrow_global_mut<PoolRegistry>(@rps_addr);
        assert!(table::contains(&registry.pools, asset_address), error::not_found(E_POOL_NOT_FOUND));
        let pool = table::borrow_mut(&mut registry.pools, asset_address);
        assert!(pool.enabled, error::invalid_state(E_POOL_DISABLED));

        let treasury_info = borrow_global<TreasuryInfo>(@rps_addr);
        let treasury_signer = account::create_signer_with_capability(&treasury_info.treasury_signer_cap);
        let treasury_addr = signer::address_of(&treasury_signer);
        let asset_obj = object::address_to_object<Metadata>(asset_address);

        let current_balance = primary_fungible_store::balance(treasury_addr, asset_obj);
        let (available_balance, effective_max_bet) = compute_effective_max_bet(
            pool,
            current_balance,
            global_config.default_max_bet_bps
        );

        assert!(bet_amount >= pool.min_bet_amount, error::invalid_argument(E_BET_TOO_LOW));
        assert!(bet_amount <= effective_max_bet, error::invalid_argument(E_BET_TOO_HIGH));

        let fee_amount = if (pool.fee_bps > 0) {
            let num = (bet_amount as u128) * (pool.fee_bps as u128);
            (((num + (BPS_DENOMINATOR as u128) - 1) / (BPS_DENOMINATOR as u128)) as u64)
        } else {
            0
        };
        assert!(bet_amount > fee_amount, error::invalid_argument(E_BET_IS_ZERO));
        let bet_amount_effective = bet_amount - fee_amount;
        let max_payout = bet_amount_effective * 2;

        assert!(available_balance >= max_payout, error::invalid_state(E_INSUFFICIENT_TREASURY_FUNDS));

        let treasury_store = primary_fungible_store::ensure_primary_store_exists(treasury_addr, asset_obj);
        dispatchable_fungible_asset::deposit(treasury_store, bet_fa);

        pool.reserved_liability = pool.reserved_liability + max_payout + fee_amount;

        let game_ledger = borrow_global_mut<GameLedger>(@rps_addr);
        if (table::contains(&game_ledger.player_pending_nonces, player_addr)) {
            assert!(
                vector::length(table::borrow(&game_ledger.player_pending_nonces, player_addr)) < MAX_PENDING_GAMES_PER_PLAYER,
                error::invalid_state(E_TOO_MANY_PENDING)
            );
        };

        let nonce = dvrf_manager::request_randomness<RpsClient>(
            &treasury_info.vrf_permit,
            string::utf8(b"fulfill_randomness")
        );

        table::add(&mut game_ledger.pending_games, nonce, PendingGame {
            player: player_addr,
            player_move,
            asset_address,
            bet_amount_effective,
            fee_amount,
            timestamp: timestamp::now_seconds(),
        });

        if (!table::contains(&game_ledger.player_pending_nonces, player_addr)) {
            table::add(&mut game_ledger.player_pending_nonces, player_addr, vector::empty<u64>());
        };
        vector::push_back(table::borrow_mut(&mut game_ledger.player_pending_nonces, player_addr), nonce);

        event::emit_event(&mut game_ledger.game_started_events, GameStartedEvent {
            nonce,
            player: player_addr,
            player_move,
            bet_amount,
            asset_address,
        });
    }

    public entry fun fulfill_randomness(
        nonce: u64,
        message: vector<u8>,
        signature: vector<u8>,
        caller_address: address,
        rng_count: u8,
        client_seed: u64
    ) acquires TreasuryInfo, GlobalConfig, PoolRegistry, GameLedger {
        let verified_result = dvrf_manager::verify_supra_callback<RpsClient>(
            nonce,
            message,
            signature,
            caller_address,
            rng_count,
            client_seed
        );
        assert!(vector::length(&verified_result) >= 1, error::internal(E_UNEXPECTED_RNG_COUNT));

        let game_ledger = borrow_global_mut<GameLedger>(@rps_addr);
        if (!table::contains(&game_ledger.pending_games, nonce)) {
            return
        };

        let pending_game = table::remove(&mut game_ledger.pending_games, nonce);
        let registry = borrow_global_mut<PoolRegistry>(@rps_addr);
        let global_config = borrow_global<GlobalConfig>(@rps_addr);

        let random_value_u256 = *vector::borrow(&verified_result, 0);
        let house_move = ((random_value_u256 % 3u256) as u8);
        let outcome = determine_outcome(pending_game.player_move, house_move);

        let treasury_info = borrow_global<TreasuryInfo>(@rps_addr);
        let treasury_signer = account::create_signer_with_capability(&treasury_info.treasury_signer_cap);
        let treasury_addr = signer::address_of(&treasury_signer);
        let asset_obj = object::address_to_object<Metadata>(pending_game.asset_address);

        if (pending_game.fee_amount > 0 && !primary_fungible_store::is_frozen(global_config.fee_address, asset_obj)) {
            payout_from_treasury(&treasury_signer, treasury_addr, asset_obj, global_config.fee_address, pending_game.fee_amount);
            release_liability(&mut registry.pools, pending_game.asset_address, pending_game.fee_amount);
        } else if (pending_game.fee_amount > 0) {
            release_liability(&mut registry.pools, pending_game.asset_address, pending_game.fee_amount);
        };

        let is_player_frozen = primary_fungible_store::is_frozen(pending_game.player, asset_obj);
        let payout_amount = if (outcome == WIN) {
            let total_payout = pending_game.bet_amount_effective * 2;
            if (is_player_frozen) {
                record_unclaimed(&mut game_ledger.unclaimed_payouts, pending_game.player, pending_game.asset_address, total_payout);
            } else {
                release_liability(&mut registry.pools, pending_game.asset_address, total_payout);
                payout_from_treasury(&treasury_signer, treasury_addr, asset_obj, pending_game.player, total_payout);
            };
            total_payout
        } else if (outcome == DRAW) {
            let draw_payout = pending_game.bet_amount_effective;
            // Reserved was 2*eff + fee: the house's half is released now; the player's
            // half is released when it is paid (immediately, or on claim if frozen).
            release_liability(&mut registry.pools, pending_game.asset_address, draw_payout);
            if (is_player_frozen) {
                record_unclaimed(&mut game_ledger.unclaimed_payouts, pending_game.player, pending_game.asset_address, draw_payout);
            } else {
                release_liability(&mut registry.pools, pending_game.asset_address, draw_payout);
                payout_from_treasury(&treasury_signer, treasury_addr, asset_obj, pending_game.player, draw_payout);
            };
            draw_payout
        } else {
            release_liability(&mut registry.pools, pending_game.asset_address, pending_game.bet_amount_effective * 2);
            0
        };

        let result = GameResult {
            nonce,
            player: pending_game.player,
            player_move: pending_game.player_move,
            house_move,
            bet_amount_effective: pending_game.bet_amount_effective,
            outcome,
            payout_amount,
            asset_address: pending_game.asset_address,
            token_symbol: fungible_asset::symbol(asset_obj),
            season: get_current_season(global_config.season_start_timestamp),
            random_value_used: random_value_u256,
        };

        table::add(&mut game_ledger.completed_games, nonce, result);
        event::emit_event(&mut game_ledger.game_result_events, result);
        remove_pending_nonce(&mut game_ledger.player_pending_nonces, pending_game.player, nonce);
    }

    public entry fun claim_unclaimed_payout(player: &signer) acquires TreasuryInfo, PoolRegistry, GameLedger {
        let player_addr = signer::address_of(player);
        let game_ledger = borrow_global_mut<GameLedger>(@rps_addr);
        if (!table::contains(&game_ledger.unclaimed_payouts, player_addr)) {
            return
        };

        let treasury_info = borrow_global<TreasuryInfo>(@rps_addr);
        let treasury_signer = account::create_signer_with_capability(&treasury_info.treasury_signer_cap);
        let treasury_addr = signer::address_of(&treasury_signer);
        let registry = borrow_global_mut<PoolRegistry>(@rps_addr);

        let list = table::remove(&mut game_ledger.unclaimed_payouts, player_addr);
        while (!vector::is_empty(&list)) {
            let entry = vector::pop_back(&mut list);
            let asset_obj = object::address_to_object<Metadata>(entry.asset_address);
            release_liability(&mut registry.pools, entry.asset_address, entry.amount);
            payout_from_treasury(&treasury_signer, treasury_addr, asset_obj, player_addr, entry.amount);
        };
    }

    public entry fun claim_refunds(player: &signer) acquires TreasuryInfo, GlobalConfig, PoolRegistry, GameLedger {
        let player_addr = signer::address_of(player);
        let game_ledger = borrow_global_mut<GameLedger>(@rps_addr);
        if (!table::contains(&game_ledger.player_pending_nonces, player_addr)) {
            return
        };

        let global_config = borrow_global<GlobalConfig>(@rps_addr);
        let treasury_info = borrow_global<TreasuryInfo>(@rps_addr);
        let treasury_signer = account::create_signer_with_capability(&treasury_info.treasury_signer_cap);
        let treasury_addr = signer::address_of(&treasury_signer);
        let registry = borrow_global_mut<PoolRegistry>(@rps_addr);
        let player_nonces = table::borrow_mut(&mut game_ledger.player_pending_nonces, player_addr);

        let current_time = timestamp::now_seconds();
        let refund_timeout = global_config.refund_timeout_seconds;

        let i = vector::length(player_nonces);
        while (i > 0) {
            i = i - 1;
            let nonce = *vector::borrow(player_nonces, i);
            if (table::contains(&game_ledger.pending_games, nonce)) {
                let pending_game = table::borrow(&game_ledger.pending_games, nonce);
                if (current_time > pending_game.timestamp + refund_timeout) {
                    let refund_amount = pending_game.bet_amount_effective + pending_game.fee_amount;
                    let total_reserved = (pending_game.bet_amount_effective * 2) + pending_game.fee_amount;
                    let asset_address = pending_game.asset_address;
                    let asset_obj = object::address_to_object<Metadata>(asset_address);

                    if (primary_fungible_store::is_frozen(player_addr, asset_obj)) {
                        release_liability(&mut registry.pools, asset_address, total_reserved - refund_amount);
                        record_unclaimed(&mut game_ledger.unclaimed_payouts, player_addr, asset_address, refund_amount);
                    } else {
                        release_liability(&mut registry.pools, asset_address, total_reserved);
                        payout_from_treasury(&treasury_signer, treasury_addr, asset_obj, player_addr, refund_amount);
                    };

                    event::emit_event(&mut game_ledger.refund_claimed_events, RefundClaimedEvent {
                        player: player_addr,
                        nonce,
                        refund_amount,
                        asset_address,
                    });

                    table::remove(&mut game_ledger.pending_games, nonce);
                    vector::swap_remove(player_nonces, i);
                };
            } else {
                vector::swap_remove(player_nonces, i);
            };
        };

        if (vector::is_empty(player_nonces)) {
            table::remove(&mut game_ledger.player_pending_nonces, player_addr);
        };
    }

    // === Administrative & Funding Functions (@FACTORY) ===

    public entry fun transfer_admin(admin: &signer, new_admin: address) acquires GlobalConfig {
        let config = borrow_global_mut<GlobalConfig>(@rps_addr);
        let old_admin = config.admin;
        assert!(signer::address_of(admin) == old_admin, error::permission_denied(E_NOT_ADMIN));
        assert!(new_admin != @0x0, error::invalid_argument(E_ZERO_ADDRESS));
        assert!(new_admin != @rps_addr, error::invalid_argument(E_SELF_ADMIN));
        assert!(new_admin != old_admin, error::invalid_argument(E_SAME_ADMIN));
        config.pending_admin = new_admin;
    }

    public entry fun accept_admin(new_admin: &signer) acquires GlobalConfig {
        let config = borrow_global_mut<GlobalConfig>(@rps_addr);
        let caller = signer::address_of(new_admin);
        assert!(config.pending_admin != @0x0 && caller == config.pending_admin, error::permission_denied(E_NOT_PENDING_ADMIN));
        config.admin = caller;
        config.pending_admin = @0x0;
    }

    public entry fun update_global_config(
        admin: &signer,
        new_fee_address: address,
        is_paused: bool,
        new_season_start_timestamp: u64,
        new_refund_timeout_seconds: u64,
        new_default_fee_bps: u16,
        new_default_max_bet_bps: u16
    ) acquires GlobalConfig {
        let config = borrow_global_mut<GlobalConfig>(@rps_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(new_fee_address != @0x0, error::invalid_argument(E_ZERO_ADDRESS));
        assert!(new_refund_timeout_seconds >= MIN_REFUND_TIMEOUT_SECONDS, error::invalid_argument(E_INVALID_TIMEOUT));
        assert!(new_default_fee_bps <= MAX_FEE_BPS, error::invalid_argument(E_INVALID_FEE_BPS));
        assert!(
            new_default_max_bet_bps > 0 && new_default_max_bet_bps <= MAX_BET_CAP_BPS,
            error::invalid_argument(E_INVALID_MAX_BET_BPS)
        );

        config.fee_address = new_fee_address;
        config.is_paused = is_paused;
        config.season_start_timestamp = new_season_start_timestamp;
        config.refund_timeout_seconds = new_refund_timeout_seconds;
        config.default_fee_bps = new_default_fee_bps;
        config.default_max_bet_bps = new_default_max_bet_bps;
    }

    /// Optional per-token override. Pass `max_bet_amount = 0` to keep the dynamic global % cap.
    public entry fun configure_fa_pool(
        admin: &signer,
        asset_address: address,
        enabled: bool,
        fee_bps: u16,
        min_bet_amount: u64,
        max_bet_amount: u64
    ) acquires GlobalConfig, PoolRegistry, GameLedger {
        let config = borrow_global<GlobalConfig>(@rps_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(fee_bps <= MAX_FEE_BPS, error::invalid_argument(E_INVALID_FEE_BPS));
        assert!(
            min_bet_amount > 0 && (max_bet_amount == 0 || min_bet_amount <= max_bet_amount),
            error::invalid_argument(E_INVALID_BET_LIMITS)
        );

        let registry = borrow_global_mut<PoolRegistry>(@rps_addr);
        if (table::contains(&registry.pools, asset_address)) {
            let pool = table::borrow_mut(&mut registry.pools, asset_address);
            pool.enabled = enabled;
            pool.fee_bps = fee_bps;
            pool.min_bet_amount = min_bet_amount;
            pool.max_bet_amount = max_bet_amount;
        } else {
            table::add(&mut registry.pools, asset_address, PoolConfig {
                enabled,
                fee_bps,
                min_bet_amount,
                max_bet_amount,
                reserved_liability: 0,
            });
            vector::push_back(&mut registry.asset_list, asset_address);
        };

        let ledger = borrow_global_mut<GameLedger>(@rps_addr);
        event::emit_event(&mut ledger.pool_configured_events, PoolConfiguredEvent {
            asset_address,
            enabled,
            fee_bps,
            min_bet_amount,
            max_bet_amount,
        });
    }

    /// Funds the treasury with a legacy CoinType. If called by admin on a new token, auto-enables its pool.
    public entry fun fund_treasury<CoinType>(
        funder: &signer,
        amount: u64
    ) acquires GlobalConfig, TreasuryInfo, PoolRegistry, GameLedger {
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));
        let asset_address = paired_asset_address<CoinType>();
        let coins = coin::withdraw<CoinType>(funder, amount);
        let fa = coin::coin_to_fungible_asset(coins);
        deposit_to_treasury_fa(signer::address_of(funder), asset_address, fa);
    }

    /// Funds the treasury with a Fungible Asset. If called by admin on a new token, auto-enables its pool.
    public entry fun fund_treasury_fa(
        funder: &signer,
        asset_address: address,
        amount: u64
    ) acquires GlobalConfig, TreasuryInfo, PoolRegistry, GameLedger {
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));
        let funder_addr = signer::address_of(funder);
        let asset_obj = object::address_to_object<Metadata>(asset_address);
        let funder_store = primary_fungible_store::primary_store(funder_addr, asset_obj);
        let fa = dispatchable_fungible_asset::withdraw(funder, funder_store, amount);
        deposit_to_treasury_fa(funder_addr, asset_address, fa);
    }

    fun deposit_to_treasury_fa(
        funder_addr: address,
        asset_address: address,
        fa: FungibleAsset
    ) acquires GlobalConfig, TreasuryInfo, PoolRegistry, GameLedger {
        let amount = fungible_asset::amount(&fa);
        let global_config = borrow_global<GlobalConfig>(@rps_addr);
        let registry = borrow_global_mut<PoolRegistry>(@rps_addr);
        let asset_obj = object::address_to_object<Metadata>(asset_address);

        if (!table::contains(&registry.pools, asset_address)) {
            assert!(funder_addr == global_config.admin, error::not_found(E_POOL_NOT_FOUND));
            let min_bet = pow10(fungible_asset::decimals(asset_obj));
            table::add(&mut registry.pools, asset_address, PoolConfig {
                enabled: true,
                fee_bps: global_config.default_fee_bps,
                min_bet_amount: min_bet,
                max_bet_amount: 0, // Dynamic % of free balance
                reserved_liability: 0,
            });
            vector::push_back(&mut registry.asset_list, asset_address);

            let ledger_cfg = borrow_global_mut<GameLedger>(@rps_addr);
            event::emit_event(&mut ledger_cfg.pool_configured_events, PoolConfiguredEvent {
                asset_address,
                enabled: true,
                fee_bps: global_config.default_fee_bps,
                min_bet_amount: min_bet,
                max_bet_amount: 0,
            });
        };

        let treasury_info = borrow_global<TreasuryInfo>(@rps_addr);
        let treasury_addr = account::get_signer_capability_address(&treasury_info.treasury_signer_cap);
        let treasury_store = primary_fungible_store::ensure_primary_store_exists(treasury_addr, asset_obj);
        dispatchable_fungible_asset::deposit(treasury_store, fa);

        let ledger = borrow_global_mut<GameLedger>(@rps_addr);
        event::emit_event(&mut ledger.treasury_update_events, TreasuryUpdateEvent {
            is_deposit: true,
            amount,
            asset_address,
        });
    }

    public entry fun withdraw_treasury(
        admin: &signer,
        asset_address: address,
        amount: u64
    ) acquires GlobalConfig, TreasuryInfo, PoolRegistry, GameLedger {
        let config = borrow_global<GlobalConfig>(@rps_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));

        let treasury_info = borrow_global<TreasuryInfo>(@rps_addr);
        let treasury_signer = account::create_signer_with_capability(&treasury_info.treasury_signer_cap);
        let treasury_addr = signer::address_of(&treasury_signer);
        let asset_obj = object::address_to_object<Metadata>(asset_address);
        let balance = primary_fungible_store::balance(treasury_addr, asset_obj);

        let registry = borrow_global<PoolRegistry>(@rps_addr);
        let reserved = if (table::contains(&registry.pools, asset_address)) {
            table::borrow(&registry.pools, asset_address).reserved_liability
        } else {
            0
        };
        assert!(balance >= reserved + amount, error::invalid_state(E_INSUFFICIENT_TREASURY_FUNDS));

        payout_from_treasury(&treasury_signer, treasury_addr, asset_obj, config.admin, amount);

        let ledger = borrow_global_mut<GameLedger>(@rps_addr);
        event::emit_event(&mut ledger.treasury_update_events, TreasuryUpdateEvent {
            is_deposit: false,
            amount,
            asset_address,
        });
    }

    public entry fun clean_history(
        admin: &signer,
        nonces: vector<u64>
    ) acquires GlobalConfig, GameLedger {
        let config = borrow_global<GlobalConfig>(@rps_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));

        let ledger = borrow_global_mut<GameLedger>(@rps_addr);
        let i = 0;
        let len = vector::length(&nonces);
        while (i < len) {
            let nonce = *vector::borrow(&nonces, i);
            if (table::contains(&ledger.completed_games, nonce)) {
                table::remove(&mut ledger.completed_games, nonce);
            };
            i = i + 1;
        };
    }

    // === View Functions ===

    #[view]
    public fun get_admin(): address acquires GlobalConfig {
        borrow_global<GlobalConfig>(@rps_addr).admin
    }

    #[view]
    public fun get_treasury_address(): address acquires TreasuryInfo {
        let info = borrow_global<TreasuryInfo>(@rps_addr);
        account::get_signer_capability_address(&info.treasury_signer_cap)
    }

    #[view]
    public fun get_treasury_balance(asset_address: address): u64 acquires TreasuryInfo {
        let info = borrow_global<TreasuryInfo>(@rps_addr);
        let treasury_addr = account::get_signer_capability_address(&info.treasury_signer_cap);
        let asset_obj = object::address_to_object<Metadata>(asset_address);
        primary_fungible_store::balance(treasury_addr, asset_obj)
    }

    #[view]
    public fun get_global_config(): (address, address, bool, u64, u64, u16, u16) acquires GlobalConfig {
        let c = borrow_global<GlobalConfig>(@rps_addr);
        (
            c.admin,
            c.fee_address,
            c.is_paused,
            c.season_start_timestamp,
            c.refund_timeout_seconds,
            c.default_fee_bps,
            c.default_max_bet_bps
        )
    }

    #[view]
    public fun get_supported_pools(): vector<PoolView> acquires GlobalConfig, TreasuryInfo, PoolRegistry {
        let global_config = borrow_global<GlobalConfig>(@rps_addr);
        let treasury_info = borrow_global<TreasuryInfo>(@rps_addr);
        let treasury_addr = account::get_signer_capability_address(&treasury_info.treasury_signer_cap);
        let registry = borrow_global<PoolRegistry>(@rps_addr);

        let result = vector::empty<PoolView>();
        let i = 0;
        let len = vector::length(&registry.asset_list);
        while (i < len) {
            let asset_address = *vector::borrow(&registry.asset_list, i);
            let pool = table::borrow(&registry.pools, asset_address);
            let asset_obj = object::address_to_object<Metadata>(asset_address);
            let treasury_balance = primary_fungible_store::balance(treasury_addr, asset_obj);
            let (available_balance, effective_max_bet) = compute_effective_max_bet(
                pool,
                treasury_balance,
                global_config.default_max_bet_bps
            );

            vector::push_back(&mut result, PoolView {
                asset_address,
                symbol: fungible_asset::symbol(asset_obj),
                name: fungible_asset::name(asset_obj),
                decimals: fungible_asset::decimals(asset_obj),
                enabled: pool.enabled,
                fee_bps: pool.fee_bps,
                min_bet_amount: pool.min_bet_amount,
                max_bet_amount: pool.max_bet_amount,
                effective_max_bet,
                treasury_balance,
                available_balance,
            });
            i = i + 1;
        };
        result
    }

    #[view]
    public fun get_pool_config(asset_address: address): Option<PoolConfig> acquires PoolRegistry {
        let registry = borrow_global<PoolRegistry>(@rps_addr);
        if (table::contains(&registry.pools, asset_address)) {
            option::some(*table::borrow(&registry.pools, asset_address))
        } else {
            option::none()
        }
    }

    #[view]
    public fun get_pending_game(nonce: u64): Option<PendingGame> acquires GameLedger {
        let ledger = borrow_global<GameLedger>(@rps_addr);
        if (table::contains(&ledger.pending_games, nonce)) {
            option::some(*table::borrow(&ledger.pending_games, nonce))
        } else {
            option::none()
        }
    }

    #[view]
    public fun get_last_pending_nonce(player_addr: address): Option<u64> acquires GameLedger {
        let ledger = borrow_global<GameLedger>(@rps_addr);
        if (table::contains(&ledger.player_pending_nonces, player_addr)) {
            let nonces = table::borrow(&ledger.player_pending_nonces, player_addr);
            if (!vector::is_empty(nonces)) {
                option::some(*vector::borrow(nonces, vector::length(nonces) - 1))
            } else {
                option::none()
            }
        } else {
            option::none()
        }
    }

    #[view]
    public fun get_game_result(nonce: u64): Option<GameResult> acquires GameLedger {
        let ledger = borrow_global<GameLedger>(@rps_addr);
        if (table::contains(&ledger.completed_games, nonce)) {
            option::some(*table::borrow(&ledger.completed_games, nonce))
        } else {
            option::none()
        }
    }
}
