module game_addr::dvrf_manager {
    use std::signer;
    use std::vector;
    use std::error;
    use std::string::{Self, String};
    use std::type_info;

    use aptos_std::table::{Self, Table};

    use supra_framework::account::{Self, SignerCapability};
    use supra_framework::coin;
    use supra_framework::event;
    use supra_framework::primary_fungible_store;
    use supra_framework::supra_coin::SupraCoin;

    use supra_addr::supra_vrf;
    use supra_addr::deposit::{Self, SupraVRFPermit, ClientFundInfo, ClientModuleInfo};

    // === Errors ===
    const E_NOT_ADMIN: u64 = 1;
    const E_INVALID_CONFIG: u64 = 3;
    const E_ZERO_ADDRESS: u64 = 4;
    const E_ZERO_AMOUNT: u64 = 5;
    const E_GAME_PAUSED: u64 = 6;
    const E_INSUFFICIENT_TREASURY: u64 = 7;
    const E_SAME_ADMIN: u64 = 8;
    const E_SELF_ADMIN: u64 = 9;
    const E_GAME_NOT_APPROVED: u64 = 10;
    const E_INVALID_CALLER: u64 = 11;
    const E_EMPTY_VRF_RESULT: u64 = 12;
    const E_NOT_PENDING_ADMIN: u64 = 13;
    const E_EMPTY_MODULE_NAME: u64 = 14;

    // === Resources ===

    struct GameKey has copy, drop, store {
        account: address,
        module_name: String,
    }

    struct VRFGlobalConfig has key {
        admin: address,
        pending_admin: address,
        vrf_rng_count: u8,
        vrf_client_seed: u64,
        vrf_confirmations: u64,
        default_max_txn_fee: u64,
    }

    struct GameVrfOverride has store, drop, copy {
        rng_count: u8,
        client_seed: u64,
        confirmations: u64,
        is_paused: bool,
    }

    struct GameOverrides has key {
        overrides: Table<GameKey, GameVrfOverride>,
    }

    struct RegisteredClients has key {
        clients: vector<address>,
    }

    struct ApprovedGames has key {
        approved: Table<GameKey, bool>,
    }

    struct TreasuryInfo has key {
        treasury_cap: SignerCapability,
    }

    // === Events ===

    #[event]
    struct AdminTransferStarted has drop, store {
        current_admin: address,
        pending_admin: address,
    }

    #[event]
    struct AdminTransferred has drop, store {
        old_admin: address,
        new_admin: address,
    }

    #[event]
    struct GameApprovalUpdated has drop, store {
        client_address: address,
        module_name: String,
        approved: bool,
    }

    #[event]
    struct GlobalConfigUpdated has drop, store {
        rng_count: u8,
        client_seed: u64,
        confirmations: u64,
        default_max_txn_fee: u64,
    }

    // === Initialization ===

    /// Invoked on package publish under the Resource Account (@game_addr).
    /// Operational VRF admin starts as @HOGL.
    fun init_module(package_signer: &signer) {
        let package_addr = signer::address_of(package_signer);

        let default_max_fee: u64 = 100_000_000; // 1 SUPRA
        if (!deposit::is_client_whitelisted_v2(package_addr)) {
            deposit::whitelist_client_address(package_signer, default_max_fee);
        };

        move_to(package_signer, VRFGlobalConfig {
            admin: @HOGL,
            pending_admin: @0x0,
            vrf_rng_count: 1,
            vrf_client_seed: 0,
            vrf_confirmations: 1,
            default_max_txn_fee: default_max_fee,
        });

        move_to(package_signer, GameOverrides {
            overrides: table::new(),
        });

        move_to(package_signer, RegisteredClients {
            clients: vector::empty(),
        });

        move_to(package_signer, ApprovedGames {
            approved: table::new(),
        });

        let (_, resource_cap) = account::create_resource_account(package_signer, b"dvrf_manager_treasury_v1");
        let resource_signer = account::create_signer_with_capability(&resource_cap);
        if (!coin::is_account_registered<SupraCoin>(signer::address_of(&resource_signer))) {
            coin::register<SupraCoin>(&resource_signer);
        };

        move_to(package_signer, TreasuryInfo { treasury_cap: resource_cap });
    }

    // ==================================================================================
    //                     PLUG-AND-PLAY API FOR GAME MODULES
    // ==================================================================================

    /// Call once inside `init_module(deployer)` of each new game:
    ///   let permit = dvrf_manager::register_game<MyClient>(deployer);
    /// - Whitelists the client account in Supra dVRF V2 using the global `default_max_txn_fee` (if not already whitelisted).
    /// - Issues and returns the `SupraVRFPermit<T>` for the game module.
    /// - Note: the game must still be approved by `@HOGL` via `approve_game` before calling `request_randomness`.
    public fun register_game<T>(
        client: &signer
    ): SupraVRFPermit<T> acquires VRFGlobalConfig {
        let client_addr = signer::address_of(client);
        let config = borrow_global<VRFGlobalConfig>(@game_addr);

        if (!deposit::is_client_whitelisted_v2(client_addr)) {
            deposit::whitelist_client_address(client, config.default_max_txn_fee);
        };

        deposit::init_vrf_module<T>(client)
    }

    fun key_from_type<T>(): GameKey {
        let ti = type_info::type_of<T>();
        GameKey {
            account: type_info::account_address(&ti),
            module_name: string::utf8(type_info::module_name(&ti)),
        }
    }

    fun make_game_key(client_address: address, module_name: String): GameKey {
        assert!(client_address != @0x0, error::invalid_argument(E_ZERO_ADDRESS));
        assert!(!string::is_empty(&module_name), error::invalid_argument(E_EMPTY_MODULE_NAME));
        GameKey {
            account: client_address,
            module_name,
        }
    }

    /// Requests randomness using centralized parameters (per-game override or global fallback).
    /// Example usage in any game:
    ///   let nonce = dvrf_manager::request_randomness<MyClient>(&permit, string::utf8(b"fulfill_randomness"));
    public fun request_randomness<T>(
        permit: &SupraVRFPermit<T>,
        callback_function: String
    ): u64 acquires VRFGlobalConfig, GameOverrides, ApprovedGames {
        let key = key_from_type<T>();
        assert!(is_approved_internal(&key), error::permission_denied(E_GAME_NOT_APPROVED));

        let (rng_count, client_seed, confirmations, is_paused) = resolve_config(&key);
        assert!(!is_paused, error::permission_denied(E_GAME_PAUSED));

        supra_vrf::rng_request_v2<T>(
            permit,
            callback_function,
            rng_count,
            client_seed,
            confirmations
        )
    }

    /// Variant for games that need dynamic `rng_count` or `client_seed` per play,
    /// while keeping centralized `confirmations`, approval, and kill-switch.
    public fun request_randomness_custom<T>(
        permit: &SupraVRFPermit<T>,
        callback_function: String,
        rng_count: u8,
        client_seed: u64
    ): u64 acquires VRFGlobalConfig, GameOverrides, ApprovedGames {
        assert!(rng_count > 0, error::invalid_argument(E_INVALID_CONFIG));
        let key = key_from_type<T>();
        assert!(is_approved_internal(&key), error::permission_denied(E_GAME_NOT_APPROVED));

        let (_g_rng, _g_seed, confirmations, is_paused) = resolve_config(&key);
        assert!(!is_paused, error::permission_denied(E_GAME_PAUSED));

        supra_vrf::rng_request_v2<T>(
            permit,
            callback_function,
            rng_count,
            client_seed,
            confirmations
        )
    }

    fun is_approved_internal(key: &GameKey): bool acquires ApprovedGames {
        let approved = &borrow_global<ApprovedGames>(@game_addr).approved;
        table::contains(approved, *key)
    }

    /// Cryptographic callback verification bound to the client module's address `<T>`.
    public fun verify_supra_callback<T>(
        nonce: u64,
        message: vector<u8>,
        signature: vector<u8>,
        caller_address: address,
        rng_count: u8,
        client_seed: u64
    ): vector<u256> {
        let expected_caller = type_info::account_address(&type_info::type_of<T>());
        assert!(caller_address == expected_caller, error::permission_denied(E_INVALID_CALLER));
        let res = supra_vrf::verify_callback(nonce, message, signature, expected_caller, rng_count, client_seed);
        assert!(vector::length(&res) >= 1, error::internal(E_EMPTY_VRF_RESULT));
        res
    }

    fun resolve_config(key: &GameKey): (u8, u64, u64, bool) acquires VRFGlobalConfig, GameOverrides {
        let overrides = borrow_global<GameOverrides>(@game_addr);
        if (table::contains(&overrides.overrides, *key)) {
            let ov = table::borrow(&overrides.overrides, *key);
            return (ov.rng_count, ov.client_seed, ov.confirmations, ov.is_paused)
        };

        let config = borrow_global<VRFGlobalConfig>(@game_addr);
        (config.vrf_rng_count, config.vrf_client_seed, config.vrf_confirmations, false)
    }

    // ==================================================================================
    //                        CENTRALIZED ADMIN & PARAMETER CONTROL
    // ==================================================================================

    public entry fun transfer_admin(admin: &signer, new_admin: address) acquires VRFGlobalConfig {
        let config = borrow_global_mut<VRFGlobalConfig>(@game_addr);
        let old_admin = config.admin;
        assert!(signer::address_of(admin) == old_admin, error::permission_denied(E_NOT_ADMIN));
        assert!(new_admin != @0x0, error::invalid_argument(E_ZERO_ADDRESS));
        assert!(new_admin != @game_addr, error::invalid_argument(E_SELF_ADMIN));
        assert!(new_admin != old_admin, error::invalid_argument(E_SAME_ADMIN));
        config.pending_admin = new_admin;
        event::emit(AdminTransferStarted {
            current_admin: old_admin,
            pending_admin: new_admin,
        });
    }

    public entry fun accept_admin(new_admin: &signer) acquires VRFGlobalConfig {
        let config = borrow_global_mut<VRFGlobalConfig>(@game_addr);
        let caller = signer::address_of(new_admin);
        assert!(config.pending_admin != @0x0 && caller == config.pending_admin, error::permission_denied(E_NOT_PENDING_ADMIN));
        let old_admin = config.admin;
        config.admin = caller;
        config.pending_admin = @0x0;
        event::emit(AdminTransferred {
            old_admin,
            new_admin: caller,
        });
    }

    public entry fun update_global_config(
        admin: &signer,
        rng_count: u8,
        client_seed: u64,
        confirmations: u64,
        default_max_txn_fee: u64
    ) acquires VRFGlobalConfig {
        let config = borrow_global_mut<VRFGlobalConfig>(@game_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(rng_count > 0 && confirmations > 0 && default_max_txn_fee > 0, error::invalid_argument(E_INVALID_CONFIG));

        config.vrf_rng_count = rng_count;
        config.vrf_client_seed = client_seed;
        config.vrf_confirmations = confirmations;
        config.default_max_txn_fee = default_max_txn_fee;
        event::emit(GlobalConfigUpdated {
            rng_count,
            client_seed,
            confirmations,
            default_max_txn_fee,
        });
    }

    public entry fun set_game_override(
        admin: &signer,
        client_address: address,
        module_name: String,
        rng_count: u8,
        client_seed: u64,
        confirmations: u64,
        is_paused: bool
    ) acquires VRFGlobalConfig, GameOverrides {
        let config = borrow_global<VRFGlobalConfig>(@game_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(rng_count > 0 && confirmations > 0, error::invalid_argument(E_INVALID_CONFIG));

        let key = make_game_key(client_address, module_name);
        let table_ref = &mut borrow_global_mut<GameOverrides>(@game_addr).overrides;
        let entry = GameVrfOverride { rng_count, client_seed, confirmations, is_paused };
        if (table::contains(table_ref, key)) {
            *table::borrow_mut(table_ref, key) = entry;
        } else {
            table::add(table_ref, key, entry);
        };
    }

    public entry fun remove_game_override(
        admin: &signer,
        client_address: address,
        module_name: String
    ) acquires VRFGlobalConfig, GameOverrides {
        let config = borrow_global<VRFGlobalConfig>(@game_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));

        let key = make_game_key(client_address, module_name);
        let table_ref = &mut borrow_global_mut<GameOverrides>(@game_addr).overrides;
        if (table::contains(table_ref, key)) {
            table::remove(table_ref, key);
        };
    }

    /// Approves a game module `(client_address, module_name)` to request randomness and adds `client_address` to monitoring.
    public entry fun approve_game(
        admin: &signer,
        client_address: address,
        module_name: String
    ) acquires VRFGlobalConfig, ApprovedGames, RegisteredClients {
        let config = borrow_global<VRFGlobalConfig>(@game_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));

        let key = make_game_key(client_address, module_name);
        let approved = &mut borrow_global_mut<ApprovedGames>(@game_addr).approved;
        if (!table::contains(approved, key)) {
            table::add(approved, key, true);
        };

        let registry = borrow_global_mut<RegisteredClients>(@game_addr);
        if (!vector::contains(&registry.clients, &client_address)) {
            vector::push_back(&mut registry.clients, client_address);
        };

        event::emit(GameApprovalUpdated {
            client_address,
            module_name,
            approved: true,
        });
    }

    /// Revokes a game module `(client_address, module_name)` from requesting randomness.
    public entry fun revoke_game(
        admin: &signer,
        client_address: address,
        module_name: String
    ) acquires VRFGlobalConfig, ApprovedGames {
        let config = borrow_global<VRFGlobalConfig>(@game_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));

        let key = make_game_key(client_address, module_name);
        let approved = &mut borrow_global_mut<ApprovedGames>(@game_addr).approved;
        if (table::contains(approved, key)) {
            table::remove(approved, key);
        };

        event::emit(GameApprovalUpdated {
            client_address,
            module_name,
            approved: false,
        });
    }

    // ==================================================================================
    //                        MULTI-CLIENT TREASURY & DVRF FUNDING
    // ==================================================================================

    /// Deposits SUPRA into the manager's central treasury for future refills.
    public entry fun deposit_to_treasury(funder: &signer, amount: u64) acquires TreasuryInfo {
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));
        let treasury = borrow_global<TreasuryInfo>(@game_addr);
        let treasury_addr = account::get_signer_capability_address(&treasury.treasury_cap);
        let coins = coin::withdraw<SupraCoin>(funder, amount);
        coin::deposit(treasury_addr, coins);
    }

    /// Withdraws SUPRA from the manager's central treasury to the current admin.
    public entry fun withdraw_from_treasury(admin: &signer, amount: u64) acquires VRFGlobalConfig, TreasuryInfo {
        let config = borrow_global<VRFGlobalConfig>(@game_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));

        let treasury = borrow_global<TreasuryInfo>(@game_addr);
        let resource_signer = account::create_signer_with_capability(&treasury.treasury_cap);
        let treasury_addr = signer::address_of(&resource_signer);
        assert!(coin::balance<SupraCoin>(treasury_addr) >= amount, error::invalid_state(E_INSUFFICIENT_TREASURY));

        let coins = coin::withdraw<SupraCoin>(&resource_signer, amount);
        primary_fungible_store::deposit(config.admin, coin::coin_to_fungible_asset(coins));
    }

    /// Refills the dVRF balance of ANY game (`client_address`) from the central treasury.
    public entry fun refill_client_from_treasury(
        admin: &signer,
        client_address: address,
        amount: u64
    ) acquires VRFGlobalConfig, TreasuryInfo {
        let config = borrow_global<VRFGlobalConfig>(@game_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));

        let treasury = borrow_global<TreasuryInfo>(@game_addr);
        let resource_signer = account::create_signer_with_capability(&treasury.treasury_cap);
        let treasury_addr = signer::address_of(&resource_signer);
        assert!(coin::balance<SupraCoin>(treasury_addr) >= amount, error::invalid_state(E_INSUFFICIENT_TREASURY));

        deposit::deposit_fund_v2(&resource_signer, client_address, amount);
    }

    /// Direct deposit from any wallet into any game's dVRF subscription.
    public entry fun deposit_to_client(
        funder: &signer,
        client_address: address,
        amount: u64
    ) {
        assert!(amount > 0, error::invalid_argument(E_ZERO_AMOUNT));
        deposit::deposit_fund_v2(funder, client_address, amount);
    }

    // ==================================================================================
    //                                   VIEW FUNCTIONS
    // ==================================================================================

    #[view]
    public fun get_admin(): address acquires VRFGlobalConfig {
        borrow_global<VRFGlobalConfig>(@game_addr).admin
    }

    #[view]
    public fun get_manager_address(): address acquires TreasuryInfo {
        let info = borrow_global<TreasuryInfo>(@game_addr);
        account::get_signer_capability_address(&info.treasury_cap)
    }

    #[view]
    public fun get_treasury_balance(): u64 acquires TreasuryInfo {
        let info = borrow_global<TreasuryInfo>(@game_addr);
        let addr = account::get_signer_capability_address(&info.treasury_cap);
        coin::balance<SupraCoin>(addr)
    }

    #[view]
    public fun get_global_config(): (address, u8, u64, u64, u64) acquires VRFGlobalConfig {
        let config = borrow_global<VRFGlobalConfig>(@game_addr);
        (
            config.admin,
            config.vrf_rng_count,
            config.vrf_client_seed,
            config.vrf_confirmations,
            config.default_max_txn_fee
        )
    }

    #[view]
    public fun get_effective_vrf_config(
        client_address: address,
        module_name: String
    ): (u8, u64, u64, bool) acquires VRFGlobalConfig, GameOverrides {
        let key = make_game_key(client_address, module_name);
        resolve_config(&key)
    }

    #[view]
    public fun is_game_approved(client_address: address, module_name: String): bool acquires ApprovedGames {
        let key = make_game_key(client_address, module_name);
        is_approved_internal(&key)
    }

    #[view]
    public fun get_registered_clients(): vector<address> acquires RegisteredClients {
        borrow_global<RegisteredClients>(@game_addr).clients
    }

    #[view]
    public fun get_subscription_health(client_address: address): (u64, u64, u64, bool, u64, u64) {
        let total = deposit::check_client_fund(client_address);
        let minimum = deposit::check_min_balance_client_v2(client_address);
        let effective = deposit::check_effective_balance_v2(client_address);
        let at_minimum = deposit::has_minimum_balance_reached_v2(client_address);
        let remaining_grant = deposit::get_client_remaining_grant(client_address);
        let max_txn_fee = deposit::check_max_txn_fee_client_v2(client_address);

        (total, minimum, effective, at_minimum, remaining_grant, max_txn_fee)
    }

    #[view]
    public fun get_all_clients_health(): vector<ClientFundInfo> acquires RegisteredClients {
        let clients = borrow_global<RegisteredClients>(@game_addr).clients;
        if (vector::is_empty(&clients)) {
            return vector::empty()
        };
        deposit::get_balance_of_client_v2(clients)
    }

    #[view]
    public fun get_client_modules(client_address: address): vector<ClientModuleInfo> {
        deposit::get_client_modules_info(client_address)
    }

    // ==================================================================================
    //                                     UNIT TESTS
    // ==================================================================================

    #[test_only]
    fun init_for_test(package_signer: &signer) {
        let default_max_fee: u64 = 100_000_000;
        move_to(package_signer, VRFGlobalConfig {
            admin: @HOGL,
            pending_admin: @0x0,
            vrf_rng_count: 1,
            vrf_client_seed: 0,
            vrf_confirmations: 1,
            default_max_txn_fee: default_max_fee,
        });
        move_to(package_signer, GameOverrides { overrides: table::new() });
        move_to(package_signer, RegisteredClients { clients: vector::empty() });
        move_to(package_signer, ApprovedGames { approved: table::new() });
        let (_, resource_cap) = account::create_resource_account(package_signer, b"dvrf_manager_treasury_v1");
        move_to(package_signer, TreasuryInfo { treasury_cap: resource_cap });
    }

    #[test(pkg = @game_addr, admin = @HOGL, new_admin = @0xBEEF)]
    fun test_module_key_isolation_and_admin_two_step(
        pkg: &signer,
        admin: &signer,
        new_admin: &signer
    ) acquires VRFGlobalConfig, GameOverrides, ApprovedGames, RegisteredClients {
        account::create_account_for_test(@game_addr);
        account::create_account_for_test(@HOGL);
        account::create_account_for_test(@0xBEEF);

        init_for_test(pkg);

        let shared_addr = @0xa284e3783bdd375cb41088cf1a5abd5fd5dc897181e06ecf98e20ea780366882;
        let wheel = string::utf8(b"supra_wheel");
        let raffle = string::utf8(b"supra_raffle");

        approve_game(admin, shared_addr, wheel);
        approve_game(admin, shared_addr, raffle);
        assert!(is_game_approved(shared_addr, wheel), 1);
        assert!(is_game_approved(shared_addr, raffle), 2);
        assert!(vector::length(&get_registered_clients()) == 1, 3);

        set_game_override(admin, shared_addr, wheel, 2, 42, 3, true);
        let (rng_w, seed_w, conf_w, paused_w) = get_effective_vrf_config(shared_addr, wheel);
        let (rng_r, seed_r, conf_r, paused_r) = get_effective_vrf_config(shared_addr, raffle);
        assert!(rng_w == 2 && seed_w == 42 && conf_w == 3 && paused_w, 4);
        assert!(rng_r == 1 && seed_r == 0 && conf_r == 1 && !paused_r, 5);

        revoke_game(admin, shared_addr, wheel);
        assert!(!is_game_approved(shared_addr, wheel), 6);
        assert!(is_game_approved(shared_addr, raffle), 7);

        transfer_admin(admin, @0xBEEF);
        assert!(get_admin() == @HOGL, 8);
        accept_admin(new_admin);
        assert!(get_admin() == @0xBEEF, 9);
    }
}