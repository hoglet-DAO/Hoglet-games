module raffle::supra_raffle {
    use std::error;
    use std::option::{Self, Option};
    use std::signer;
    use std::string::{Self, String};
    use std::vector;

    use aptos_std::smart_table;
    use aptos_std::table::{Self, Table};
    use aptos_token::token::{Self, TokenId};
    use aptos_token_objects::token as token_v2;

    use supra_framework::account::{Self, SignerCapability};
    use supra_framework::coin;
    use supra_framework::dispatchable_fungible_asset;
    use supra_framework::event::{Self, EventHandle};
    use supra_framework::fungible_asset::Metadata;
    use supra_framework::object;
    use supra_framework::primary_fungible_store;
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::timestamp;

    use supra_addr::deposit::{Self, SupraVRFPermit};
    use game_addr::dvrf_manager;

    // ==================================================================================
    //                                   CONSTANTS
    // ==================================================================================

    const E_NOT_ADMIN: u64 = 1;
    const E_GAME_NOT_FOUND: u64 = 4;
    const E_NO_PARTICIPANTS: u64 = 8;
    const E_TOO_EARLY_TO_REFUND: u64 = 9;
    const E_INVALID_AMOUNT: u64 = 11;
    const E_ZERO_ADDRESS: u64 = 12;
    const E_SAME_ADMIN: u64 = 13;
    const E_SELF_ADMIN: u64 = 14;
    const E_COIN_NOT_PAIRED: u64 = 15;
    const E_NOT_PENDING_ADMIN: u64 = 16;
    const E_TOO_MANY_PARTICIPANTS: u64 = 17;
    const E_DUPLICATE_PARTICIPANT: u64 = 18;

    const ASSET_TYPE_FA: u8 = 1;
    const ASSET_TYPE_NFT_V1: u8 = 2;
    const ASSET_TYPE_NFT_V2: u8 = 3;
    const REFUND_DELAY_SECONDS: u64 = 3600;
    const DEFAULT_MAX_PARTICIPANTS: u64 = 500;
    const HARD_MAX_PARTICIPANTS: u64 = 500;

    // ==================================================================================
    //                                   STRUCTS
    // ==================================================================================

    struct RaffleClient has store {}

    struct RaffleAsset has store, drop, copy {
        asset_type: u8,
        amount: u64,
        object_address: Option<address>,
        v1_token_id: Option<TokenId>,
    }

    struct PendingRaffle has store, drop {
        creator: address,
        participants: vector<address>,
        prize: RaffleAsset,
        creation_time: u64,
    }

    struct RaffleResult has store, drop, copy {
        nonce: u64,
        creator: address,
        winner: address,
        prize_amount: u64,
        asset_type: u8,
        completed_at: u64,
        random_number: u256,
        participants_count: u64,
    }

    struct RaffleState has key {
        treasury_cap: SignerCapability,
        vrf_permit: SupraVRFPermit<RaffleClient>,
        pending_raffles: Table<u64, PendingRaffle>,
        completed_raffles: Table<u64, RaffleResult>,
        creator_nonces: Table<address, vector<u64>>,
        claimable_v1_prizes: Table<address, vector<TokenId>>,
        raffle_created_events: EventHandle<RaffleCreatedEvent>,
        raffle_completed_events: EventHandle<RaffleCompletedEvent>,
        raffle_refunded_events: EventHandle<RaffleRefundedEvent>,
        v1_claimed_events: EventHandle<V1ClaimedEvent>,
    }

    struct RaffleConfig has key {
        admin: address,
        pending_admin: address,
        fee_recipient: address,
        creation_fee: u64,
        max_participants: u64,
    }

    struct RaffleStatusView has drop, copy, store {
        status: u8,
        creator: address,
        winner: Option<address>,
        prize_amount: u64,
        asset_type: u8,
        participants_count: u64,
        nonce: u64,
        random_number: Option<u256>,
        completed_at: u64,
    }

    struct RaffleCreatedEvent has drop, store {
        nonce: u64,
        creator: address,
        count: u64,
    }

    struct RaffleCompletedEvent has drop, store {
        nonce: u64,
        winner: address,
        amount: u64,
        random_number: u256,
        participants_count: u64,
    }

    struct RaffleRefundedEvent has drop, store {
        nonce: u64,
        creator: address,
        amount: u64,
    }

    struct V1ClaimedEvent has drop, store {
        winner: address,
        token_id: TokenId,
    }

    // ==================================================================================
    //                                INITIALIZATION
    // ==================================================================================

    fun init_module(package_signer: &signer) {
        let (resource_signer, resource_cap) = account::create_resource_account(
            package_signer,
            b"raffle_treasury_v3"
        );
        let vrf_permit = dvrf_manager::register_game_with_config<RaffleClient>(package_signer, 1, 0, 2);

        move_to(package_signer, RaffleState {
            treasury_cap: resource_cap,
            vrf_permit,
            pending_raffles: table::new(),
            completed_raffles: table::new(),
            creator_nonces: table::new(),
            claimable_v1_prizes: table::new(),
            raffle_created_events: account::new_event_handle<RaffleCreatedEvent>(package_signer),
            raffle_completed_events: account::new_event_handle<RaffleCompletedEvent>(package_signer),
            raffle_refunded_events: account::new_event_handle<RaffleRefundedEvent>(package_signer),
            v1_claimed_events: account::new_event_handle<V1ClaimedEvent>(package_signer),
        });

        if (!coin::is_account_registered<SupraCoin>(signer::address_of(&resource_signer))) {
            coin::register<SupraCoin>(&resource_signer);
        };
        token::initialize_token_store(&resource_signer);
        token::opt_in_direct_transfer(&resource_signer, true);

        move_to(package_signer, RaffleConfig {
            admin: @FACTORY,
            pending_admin: @0x0,
            fee_recipient: @FACTORY,
            creation_fee: 100_000_000, // 1 SUPRA
            max_participants: DEFAULT_MAX_PARTICIPANTS,
        });
    }

    // ==================================================================================
    //                           1. CREATE RAFFLE (Entry Points)
    // ==================================================================================

    public entry fun create_coin_raffle<CoinType>(
        creator: &signer,
        participants: vector<address>,
        amount: u64
    ) acquires RaffleState, RaffleConfig {
        assert!(amount > 0, error::invalid_argument(E_INVALID_AMOUNT));
        let opt_meta = coin::paired_metadata<CoinType>();
        assert!(option::is_some(&opt_meta), error::invalid_argument(E_COIN_NOT_PAIRED));
        let metadata = option::extract(&mut opt_meta);
        let asset_addr = object::object_address(&metadata);

        let coins = coin::withdraw<CoinType>(creator, amount);
        let state = borrow_global_mut<RaffleState>(@roulette_addr);
        let treasury_addr = account::get_signer_capability_address(&state.treasury_cap);
        primary_fungible_store::deposit(treasury_addr, coin::coin_to_fungible_asset(coins));

        execute_raffle(
            creator,
            participants,
            RaffleAsset {
                asset_type: ASSET_TYPE_FA,
                amount,
                object_address: option::some(asset_addr),
                v1_token_id: option::none(),
            },
            state
        );
    }

    public entry fun create_fa_raffle(
        creator: &signer,
        participants: vector<address>,
        asset_address: address,
        amount: u64
    ) acquires RaffleState, RaffleConfig {
        assert!(amount > 0, error::invalid_argument(E_INVALID_AMOUNT));
        let state = borrow_global_mut<RaffleState>(@roulette_addr);
        let treasury_addr = account::get_signer_capability_address(&state.treasury_cap);
        let asset_obj = object::address_to_object<Metadata>(asset_address);
        let creator_store = primary_fungible_store::primary_store(signer::address_of(creator), asset_obj);
        let assets = dispatchable_fungible_asset::withdraw(creator, creator_store, amount);

        let treasury_store = primary_fungible_store::ensure_primary_store_exists(treasury_addr, asset_obj);
        dispatchable_fungible_asset::deposit(treasury_store, assets);

        execute_raffle(
            creator,
            participants,
            RaffleAsset {
                asset_type: ASSET_TYPE_FA,
                amount,
                object_address: option::some(asset_address),
                v1_token_id: option::none(),
            },
            state
        );
    }

    public entry fun create_nft_v1_raffle(
        creator: &signer,
        participants: vector<address>,
        creator_addr: address,
        collection: String,
        name: String,
        prop_ver: u64
    ) acquires RaffleState, RaffleConfig {
        let state = borrow_global_mut<RaffleState>(@roulette_addr);
        let treasury_addr = account::get_signer_capability_address(&state.treasury_cap);
        let token_id = token::create_token_id_raw(creator_addr, collection, name, prop_ver);
        token::transfer(creator, token_id, treasury_addr, 1);

        execute_raffle(
            creator,
            participants,
            RaffleAsset {
                asset_type: ASSET_TYPE_NFT_V1,
                amount: 1,
                object_address: option::none(),
                v1_token_id: option::some(token_id),
            },
            state
        );
    }

    public entry fun create_nft_v2_raffle(
        creator: &signer,
        participants: vector<address>,
        object_address: address
    ) acquires RaffleState, RaffleConfig {
        let state = borrow_global_mut<RaffleState>(@roulette_addr);
        let treasury_addr = account::get_signer_capability_address(&state.treasury_cap);
        let obj = object::address_to_object<token_v2::Token>(object_address);
        object::transfer(creator, obj, treasury_addr);

        execute_raffle(
            creator,
            participants,
            RaffleAsset {
                asset_type: ASSET_TYPE_NFT_V2,
                amount: 1,
                object_address: option::some(object_address),
                v1_token_id: option::none(),
            },
            state
        );
    }

    fun execute_raffle(
        creator: &signer,
        participants: vector<address>,
        prize: RaffleAsset,
        state: &mut RaffleState
    ) acquires RaffleConfig {
        let creator_addr = signer::address_of(creator);
        let count_len = vector::length(&participants);
        assert!(count_len > 0, error::invalid_argument(E_NO_PARTICIPANTS));

        let i = 0;
        let seen = smart_table::new<address, bool>();
        while (i < count_len) {
            let participant = *vector::borrow(&participants, i);
            assert!(participant != @0x0, error::invalid_argument(E_ZERO_ADDRESS));
            assert!(!smart_table::contains(&seen, participant), error::invalid_argument(E_DUPLICATE_PARTICIPANT));
            smart_table::add(&mut seen, participant, true);
            i = i + 1;
        };
        smart_table::destroy(seen);

        let config = borrow_global<RaffleConfig>(@roulette_addr);
        assert!(count_len <= config.max_participants, error::invalid_argument(E_TOO_MANY_PARTICIPANTS));
        if (config.creation_fee > 0) {
            let fee = coin::withdraw<SupraCoin>(creator, config.creation_fee);
            primary_fungible_store::deposit(config.fee_recipient, coin::coin_to_fungible_asset(fee));
        };

        let nonce = dvrf_manager::request_randomness<RaffleClient>(
            &state.vrf_permit,
            string::utf8(b"fulfill_randomness")
        );

        table::add(&mut state.pending_raffles, nonce, PendingRaffle {
            creator: creator_addr,
            participants,
            prize,
            creation_time: timestamp::now_seconds(),
        });

        // shortcut: per-creator history has no pruning (it is the only way a client
        // can list a host's raffles); add a clean_history if a host ever hits thousands.
        if (!table::contains(&state.creator_nonces, creator_addr)) {
            table::add(&mut state.creator_nonces, creator_addr, vector::empty());
        };
        vector::push_back(table::borrow_mut(&mut state.creator_nonces, creator_addr), nonce);

        event::emit_event(&mut state.raffle_created_events, RaffleCreatedEvent {
            nonce,
            creator: creator_addr,
            count: count_len,
        });
    }

    // ==================================================================================
    //                           2. CALLBACK & RECOVERY
    // ==================================================================================

    /// Legacy NFTs (V1) can only be pushed to an account that opted in; the rest
    /// are queued for claim_v1_prizes so a missing opt-in never blocks the payout.
    fun deliver_v1_prize(
        resource_signer: &signer,
        token_id: TokenId,
        recipient: address,
        claimable: &mut Table<address, vector<TokenId>>
    ) {
        if (token::get_direct_transfer(recipient)) {
            let v1_token = token::withdraw_token(resource_signer, token_id, 1);
            token::direct_deposit_with_opt_in(recipient, v1_token);
        } else {
            if (!table::contains(claimable, recipient)) {
                table::add(claimable, recipient, vector::empty<TokenId>());
            };
            vector::push_back(table::borrow_mut(claimable, recipient), token_id);
        };
    }

    fun payout_raffle_prize(
        resource_signer: &signer,
        prize: &RaffleAsset,
        recipient: address
    ) {
        if (prize.asset_type == ASSET_TYPE_FA) {
            let asset_addr = *option::borrow(&prize.object_address);
            let asset_obj = object::address_to_object<Metadata>(asset_addr);
            let resource_addr = signer::address_of(resource_signer);
            let treasury_store = primary_fungible_store::primary_store(resource_addr, asset_obj);
            let assets = dispatchable_fungible_asset::withdraw(resource_signer, treasury_store, prize.amount);
            let recipient_store = primary_fungible_store::ensure_primary_store_exists(recipient, asset_obj);
            dispatchable_fungible_asset::deposit(recipient_store, assets);
        } else if (prize.asset_type == ASSET_TYPE_NFT_V2) {
            let obj_addr = *option::borrow(&prize.object_address);
            let obj = object::address_to_object<token_v2::Token>(obj_addr);
            object::transfer(resource_signer, obj, recipient);
        } else if (prize.asset_type == ASSET_TYPE_NFT_V1) {
            let token_id = *option::borrow(&prize.v1_token_id);
            token::transfer(resource_signer, token_id, recipient, 1);
        };
    }

    fun remove_creator_pending_nonce(
        creator_nonces: &mut Table<address, vector<u64>>,
        creator: address,
        nonce: u64
    ) {
        if (table::contains(creator_nonces, creator)) {
            let nonces = table::borrow_mut(creator_nonces, creator);
            let (found, idx) = vector::index_of(nonces, &nonce);
            if (found) {
                vector::swap_remove(nonces, idx);
                if (vector::is_empty(nonces)) {
                    table::remove(creator_nonces, creator);
                };
            };
        };
    }

    public entry fun fulfill_randomness(
        nonce: u64,
        message: vector<u8>,
        signature: vector<u8>,
        caller_address: address,
        rng_count: u8,
        client_seed: u64
    ) acquires RaffleState {
        let verified = dvrf_manager::verify_supra_callback<RaffleClient>(
            nonce,
            message,
            signature,
            caller_address,
            rng_count,
            client_seed
        );
        let random_val = *vector::borrow(&verified, 0);

        let state = borrow_global_mut<RaffleState>(@roulette_addr);
        if (!table::contains(&state.pending_raffles, nonce)) { return };

        let participants_len = {
            let raffle_ref = table::borrow(&state.pending_raffles, nonce);
            vector::length(&raffle_ref.participants)
        };
        // Creation guarantees at least one participant; if that ever breaks, fail here
        // instead of removing the pending entry and stranding the prize.
        assert!(participants_len > 0, error::invalid_state(E_NO_PARTICIPANTS));

        // Nonce stays in creator_nonces: clients (and the live UI) poll
        // get_last_pending_nonce to discover the result of a completed raffle.
        let raffle = table::remove(&mut state.pending_raffles, nonce);

        let winner_index = ((random_val % (participants_len as u256)) as u64);
        let winner_addr = *vector::borrow(&raffle.participants, winner_index);
        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);

        if (raffle.prize.asset_type == ASSET_TYPE_NFT_V1) {
            let token_id = *option::borrow(&raffle.prize.v1_token_id);
            deliver_v1_prize(&resource_signer, token_id, winner_addr, &mut state.claimable_v1_prizes);
        } else {
            payout_raffle_prize(&resource_signer, &raffle.prize, winner_addr);
        };

        table::add(&mut state.completed_raffles, nonce, RaffleResult {
            nonce,
            creator: raffle.creator,
            winner: winner_addr,
            prize_amount: raffle.prize.amount,
            asset_type: raffle.prize.asset_type,
            completed_at: timestamp::now_seconds(),
            random_number: random_val,
            participants_count: participants_len,
        });

        event::emit_event(&mut state.raffle_completed_events, RaffleCompletedEvent {
            nonce,
            winner: winner_addr,
            amount: raffle.prize.amount,
            random_number: random_val,
            participants_count: participants_len,
        });
    }

    /// Permissionless after REFUND_DELAY_SECONDS. The prize always goes back to the
    /// raffle creator, so anyone (keeper, UI, creator) can unstick a dead dVRF request.
    /// Legacy NFTs (V1) need the recipient's signer, so they land in claimable_v1_prizes.
    public entry fun recover_stuck_asset(
        _caller: &signer,
        nonce: u64
    ) acquires RaffleState {
        let state = borrow_global_mut<RaffleState>(@roulette_addr);
        assert!(table::contains(&state.pending_raffles, nonce), error::not_found(E_GAME_NOT_FOUND));

        let raffle_ref = table::borrow(&state.pending_raffles, nonce);
        assert!(
            timestamp::now_seconds() > raffle_ref.creation_time + REFUND_DELAY_SECONDS,
            error::invalid_state(E_TOO_EARLY_TO_REFUND)
        );
        let creator_addr = raffle_ref.creator;

        let raffle = table::remove(&mut state.pending_raffles, nonce);
        remove_creator_pending_nonce(&mut state.creator_nonces, creator_addr, nonce);
        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        if (raffle.prize.asset_type == ASSET_TYPE_NFT_V1) {
            let token_id = *option::borrow(&raffle.prize.v1_token_id);
            deliver_v1_prize(&resource_signer, token_id, creator_addr, &mut state.claimable_v1_prizes);
        } else {
            payout_raffle_prize(&resource_signer, &raffle.prize, creator_addr);
        };

        event::emit_event(&mut state.raffle_refunded_events, RaffleRefundedEvent {
            nonce,
            creator: creator_addr,
            amount: raffle.prize.amount,
        });
    }

    /// Claims all won Legacy NFT (V1) prizes using the winner's signer (no opt_in_direct_transfer needed).
    public entry fun claim_v1_prizes(winner: &signer) acquires RaffleState {
        let winner_addr = signer::address_of(winner);
        let state = borrow_global_mut<RaffleState>(@roulette_addr);
        if (!table::contains(&state.claimable_v1_prizes, winner_addr)) {
            return
        };

        let resource_signer = account::create_signer_with_capability(&state.treasury_cap);
        let ids = table::remove(&mut state.claimable_v1_prizes, winner_addr);
        while (!vector::is_empty(&ids)) {
            let token_id = vector::pop_back(&mut ids);
            let v1_token = token::withdraw_token(&resource_signer, token_id, 1);
            token::deposit_token(winner, v1_token);
            event::emit_event(&mut state.v1_claimed_events, V1ClaimedEvent {
                winner: winner_addr,
                token_id,
            });
        };
    }

    // ==================================================================================
    //                                 ADMIN FUNCTIONS
    // ==================================================================================

    public entry fun transfer_admin(admin: &signer, new_admin: address) acquires RaffleConfig {
        let config = borrow_global_mut<RaffleConfig>(@roulette_addr);
        let old_admin = config.admin;
        assert!(signer::address_of(admin) == old_admin, error::permission_denied(E_NOT_ADMIN));
        assert!(new_admin != @0x0, error::invalid_argument(E_ZERO_ADDRESS));
        assert!(new_admin != @roulette_addr, error::invalid_argument(E_SELF_ADMIN));
        assert!(new_admin != old_admin, error::invalid_argument(E_SAME_ADMIN));
        config.pending_admin = new_admin;
    }

    public entry fun accept_admin(new_admin: &signer) acquires RaffleConfig {
        let config = borrow_global_mut<RaffleConfig>(@roulette_addr);
        let caller = signer::address_of(new_admin);
        assert!(config.pending_admin != @0x0 && caller == config.pending_admin, error::permission_denied(E_NOT_PENDING_ADMIN));
        config.admin = caller;
        config.pending_admin = @0x0;
    }

    public entry fun set_raffle_config(
        admin: &signer,
        new_fee: u64,
        new_recipient: address
    ) acquires RaffleConfig {
        let config = borrow_global_mut<RaffleConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(new_recipient != @0x0, error::invalid_argument(E_ZERO_ADDRESS));

        config.creation_fee = new_fee;
        config.fee_recipient = new_recipient;
    }

    public entry fun set_max_participants(
        admin: &signer,
        max_participants: u64
    ) acquires RaffleConfig {
        let config = borrow_global_mut<RaffleConfig>(@roulette_addr);
        assert!(signer::address_of(admin) == config.admin, error::permission_denied(E_NOT_ADMIN));
        assert!(
            max_participants > 0 && max_participants <= HARD_MAX_PARTICIPANTS,
            error::invalid_argument(E_INVALID_AMOUNT)
        );
        config.max_participants = max_participants;
    }

    // ==================================================================================
    //                           4. VIEWS (Frontend Queries)
    // ==================================================================================

    #[view]
    public fun get_last_pending_nonce(creator_addr: address): Option<u64> acquires RaffleState {
        let state = borrow_global<RaffleState>(@roulette_addr);
        if (table::contains(&state.creator_nonces, creator_addr)) {
            let nonces = table::borrow(&state.creator_nonces, creator_addr);
            if (!vector::is_empty(nonces)) {
                option::some(*vector::borrow(nonces, vector::length(nonces) - 1))
            } else {
                option::none()
            }
        } else {
            option::none()
        }
    }

    // All nonces created by `creator_addr`, oldest first. Lets any client list a
    // host's raffles without scanning their transaction history.
    #[view]
    public fun get_creator_nonces(creator_addr: address): vector<u64> acquires RaffleState {
        let state = borrow_global<RaffleState>(@roulette_addr);
        if (table::contains(&state.creator_nonces, creator_addr)) {
            *table::borrow(&state.creator_nonces, creator_addr)
        } else {
            vector::empty<u64>()
        }
    }

    #[view]
    public fun get_raffle_status(nonce: u64): RaffleStatusView acquires RaffleState {
        let state = borrow_global<RaffleState>(@roulette_addr);

        if (table::contains(&state.pending_raffles, nonce)) {
            let r = table::borrow(&state.pending_raffles, nonce);
            return RaffleStatusView {
                status: 1,
                creator: r.creator,
                winner: option::none(),
                prize_amount: r.prize.amount,
                asset_type: r.prize.asset_type,
                participants_count: vector::length(&r.participants),
                nonce,
                random_number: option::none(),
                completed_at: 0,
            }
        };

        if (table::contains(&state.completed_raffles, nonce)) {
            let r = table::borrow(&state.completed_raffles, nonce);
            return RaffleStatusView {
                status: 2,
                creator: r.creator,
                winner: option::some(r.winner),
                prize_amount: r.prize_amount,
                asset_type: r.asset_type,
                participants_count: r.participants_count,
                nonce,
                random_number: option::some(r.random_number),
                completed_at: r.completed_at,
            }
        };

        RaffleStatusView {
            status: 0,
            creator: @0x0,
            winner: option::none(),
            prize_amount: 0,
            asset_type: 0,
            participants_count: 0,
            nonce: 0,
            random_number: option::none(),
            completed_at: 0,
        }
    }

    #[view]
    public fun get_treasury_address(): address acquires RaffleState {
        let state = borrow_global<RaffleState>(@roulette_addr);
        account::get_signer_capability_address(&state.treasury_cap)
    }

    #[view]
    public fun get_raffle_config(): (u64, address, address, u64) acquires RaffleConfig {
        let config = borrow_global<RaffleConfig>(@roulette_addr);
        (config.creation_fee, config.fee_recipient, config.admin, config.max_participants)
    }

    #[view]
    public fun get_creation_fee(): u64 acquires RaffleConfig {
        borrow_global<RaffleConfig>(@roulette_addr).creation_fee
    }

    #[view]
    public fun get_claimable_v1_prizes(winner_addr: address): vector<TokenId> acquires RaffleState {
        let state = borrow_global<RaffleState>(@roulette_addr);
        if (table::contains(&state.claimable_v1_prizes, winner_addr)) {
            *table::borrow(&state.claimable_v1_prizes, winner_addr)
        } else {
            vector::empty()
        }
    }
}
