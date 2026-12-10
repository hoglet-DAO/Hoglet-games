module no_loss_lottery::no_loss_lottery {
    friend no_loss_lottery::flash_loan;

    use std::signer;
    use std::error;
    use std::vector;
    use std::option::{Self, Option};
    use std::string;

    use aptos_std::smart_table::{Self, SmartTable};
    use aptos_std::math128;
    use aptos_std::object::{Self, Object};

    use supra_framework::coin::{Self};
    use supra_framework::supra_coin::SupraCoin;
    use supra_framework::account::{Self, SignerCapability};
    use supra_framework::fungible_asset::{Self, Metadata, FungibleAsset};
    use supra_framework::primary_fungible_store;
    use supra_framework::timestamp;
    use supra_framework::reconfiguration::current_epoch as framework_epoch;
    use supra_framework::event::{Self};

    // Core External Protocols
    use dfmm_framework::poel;
    use dfmm_framework::iAsset;

    // Oracle & VRF Integration
    use supra_addr::deposit::SupraVRFPermit;
    use game_addr::dvrf_manager;

    // ==================================================================================
    //                                   CONSTANTS
    // ==================================================================================

    const ENOT_ADMIN: u64 = 1;
    const EZERO_AMOUNT: u64 = 2;
    const EINSUFFICIENT_POSITION: u64 = 4;
    const ENO_ACTIVE_TICKETS: u64 = 7;
    const EVRF_NOT_EXPECTED: u64 = 8;
    const EWITHDRAWALS_LOCKED: u64 = 12;
    const EDRAW_TOO_EARLY: u64 = 14;
    /// Asset has no valid price in PoEL/Oracle (zero price or unregistered).
    const EORACLE_PRICE_ZERO: u64 = 16;
    /// Oracle price is older than MAX_ORACLE_STALENESS_MS.
    const EORACLE_STALE: u64 = 17;
    const EZERO_ADDRESS: u64 = 18;
    const ESAME_ADMIN: u64 = 19;
    const ESELF_ADMIN: u64 = 20;
    const E_NOT_PENDING_ADMIN: u64 = 21;
    const E_DEPOSIT_TOO_SMALL: u64 = 22;
    const E_PENDING_ACTIVATION_REMAINING: u64 = 23;
    const E_FENWICK_FULL: u64 = 24;

    const SEED: vector<u8> = b"NO_LOSS_LOTTERY_V2";

    const ASSET_DECIMALS: u64 = 8;   // iAssets are normalized to 8 decimals
    const TICKET_DECIMALS: u64 = 6;  // 1 ticket = 1 micro-USD of deposited value
    const MIN_TICKETS_PER_DEPOSIT: u128 = 1_000_000; // $1.00 USD minimum deposit value

    const DEFAULT_DRAW_INTERVAL_SEC: u64 = 604800; // 7 days between prize draws
    const MAX_DRAW_ACTIVATION_BATCH: u64 = 200;

    /// Fixed Fenwick bound. Every add/sub/query must use the same size: with a growing
    /// size, nodes above the current count never receive the earlier tickets and the
    /// winner query drifts.
    const FENWICK_SIZE: u64 = 1_048_576; // 2^20


    /// Max oracle price age (15 minutes). 0 = constant price (stablecoin sentinel).
    const MAX_ORACLE_STALENESS_MS: u64 = 900_000;

    // ==================================================================================
    //                                   STRUCTS
    // ==================================================================================

    struct LotteryClient has store {}

    /// Unified position entry per asset
    struct AssetPosition has copy, drop, store {
        asset: Object<Metadata>,
        deposit_amount: u64,
        tickets: u128,
    }

    struct UserPosition has copy, drop, store {
        positions: vector<AssetPosition>,
    }

    /// User's ticket state with lazy epoch activation and Fenwick tree sync
    struct UserTicketState has copy, drop, store {
        active_tickets: u128,
        pending_tickets: u128,
        pending_epoch: u64,
        in_pending_queue: bool,
    }

    /// Asset price read from the authoritative PoEL registry (never from a local lottery map).
    struct PriceInfo has copy, drop {
        value: u128,
        decimals: u16,
        timestamp_ms: u64,
    }

    struct GlobalState has key {
        admin: address,
        pending_admin: address,
        vault_address: address,
        treasury_cap: SignerCapability,
        vrf_permit: Option<SupraVRFPermit<LotteryClient>>,

        current_epoch: u64,
        total_tickets_active: u128,
        total_tickets_pending: u128,

        awaiting_randomness: bool,
        /// Nonce of the active VRF request. Any other callback nonce is ignored.
        pending_vrf_nonce: u64,
        flash_loans_enabled: bool,
        last_harvest_claim_epoch: u64,

        /// Accumulated prize: vault SUPRA sourced ONLY from PoEL rewards.
        /// Never used to pay or return user principal.
        prize_pool: u64,

        // Keeper cadence guard: anyone may draw, but no more often than this.
        min_draw_interval_sec: u64,
        last_draw_ts: u64,

        user_tickets: SmartTable<address, UserTicketState>,
        user_positions: SmartTable<address, UserPosition>,

        // Fenwick Tree (1-indexed) for O(log N) winner selection
        next_participant_id: u64,
        user_to_id: SmartTable<address, u64>,
        id_to_user: SmartTable<u64, address>,
        fenwick_tree: SmartTable<u64, u128>,
        pending_activation_queue: vector<address>,

        /// Assets the vault has touched at least once. harvest() iterates only over these:
        /// PoEL aborts if the vault has no internal entry for an asset.
        vault_assets: SmartTable<Object<Metadata>, bool>,
        total_deposited_per_asset: SmartTable<Object<Metadata>, u64>,
    }

    // ==================================================================================
    //                                    EVENTS
    // ==================================================================================

    #[event]
    struct Deposited has copy, drop, store {
        user: address,
        asset: Object<Metadata>,
        amount: u64,
        tickets: u128,
    }

    #[event]
    struct WithdrawCompleted has copy, drop, store {
        user: address,
        asset: Object<Metadata>,
        amount: u64,
        tickets_removed: u128,
    }

    #[event]
    struct HarvestClaimed has copy, drop, store {
        epoch: u64,
    }

    #[event]
    struct DrawRequested has copy, drop, store {
        epoch: u64,
        prize_pool: u64,
    }

    #[event]
    struct WinnerSelected has copy, drop, store {
        epoch: u64,
        winner: address,
        prize: u64,
        random_number: u256,
        winning_index: u128,
        total_tickets_active: u128,
        /// Winning slot: tickets [winner_start, winner_start + winner_tickets).
        winner_start: u128,
        winner_tickets: u128,
    }

    #[event]
    struct RoundRolledOver has copy, drop, store {
        new_epoch: u64,
        activated_tickets: u128,
    }

    #[event]
    struct AdminTransferStarted has copy, drop, store {
        current_admin: address,
        pending_admin: address,
    }

    #[event]
    struct AdminTransferred has copy, drop, store {
        old_admin: address,
        new_admin: address,
    }

    // ==================================================================================
    //                                INITIALIZATION
    // ==================================================================================

    fun init_module(admin: &signer) {
        let (lottery_signer, treasury_cap) = account::create_resource_account(admin, SEED);
        let vault_address = signer::address_of(&lottery_signer);

        // Pre-register SupraCoin CoinStore so PoEL withdraw_rewards never aborts with ECOIN_STORE_NOT_PUBLISHED.
        if (!coin::is_account_registered<SupraCoin>(vault_address)) {
            coin::register<SupraCoin>(&lottery_signer);
        };

        let permit = dvrf_manager::register_game<LotteryClient>(admin);

        move_to(admin, GlobalState {
            admin: @HOGL,
            pending_admin: @0x0,
            vault_address,
            treasury_cap,
            vrf_permit: option::some(permit),
            current_epoch: 1,
            total_tickets_active: 0,
            total_tickets_pending: 0,
            awaiting_randomness: false,
            pending_vrf_nonce: 0,
            flash_loans_enabled: true,
            last_harvest_claim_epoch: 0,
            prize_pool: 0,
            min_draw_interval_sec: DEFAULT_DRAW_INTERVAL_SEC,
            last_draw_ts: timestamp::now_seconds(),
            user_tickets: smart_table::new(),
            user_positions: smart_table::new(),
            next_participant_id: 0,
            user_to_id: smart_table::new(),
            id_to_user: smart_table::new(),
            fenwick_tree: smart_table::new(),
            pending_activation_queue: vector::empty(),
            vault_assets: smart_table::new(),
            total_deposited_per_asset: smart_table::new(),
        });
    }

    // ==================================================================================
    //                                  ADMIN ACTIONS
    // ==================================================================================

    fun assert_admin(state: &GlobalState, admin: &signer) {
        assert!(signer::address_of(admin) == state.admin, error::permission_denied(ENOT_ADMIN));
    }

    public entry fun transfer_admin(admin: &signer, new_admin: address) acquires GlobalState {
        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        assert_admin(state, admin);
        assert!(new_admin != @0x0, error::invalid_argument(EZERO_ADDRESS));
        assert!(new_admin != @no_loss_lottery, error::invalid_argument(ESELF_ADMIN));
        assert!(new_admin != state.admin, error::invalid_argument(ESAME_ADMIN));
        state.pending_admin = new_admin;
        event::emit(AdminTransferStarted {
            current_admin: state.admin,
            pending_admin: new_admin,
        });
    }

    public entry fun accept_admin(new_admin: &signer) acquires GlobalState {
        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        let caller = signer::address_of(new_admin);
        assert!(state.pending_admin != @0x0 && caller == state.pending_admin, error::permission_denied(E_NOT_PENDING_ADMIN));
        let old_admin = state.admin;
        state.admin = caller;
        state.pending_admin = @0x0;
        event::emit(AdminTransferred {
            old_admin,
            new_admin: caller,
        });
    }

    public entry fun set_flash_loans(admin: &signer, enabled: bool) acquires GlobalState {
        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        assert_admin(state, admin);
        state.flash_loans_enabled = enabled;
    }

    /// Cancels the active VRF request by invalidating its nonce so an in-flight callback
    /// cannot resolve a new round. Keeps the accumulated prize pool intact.
    public entry fun reset_randomness(admin: &signer) acquires GlobalState {
        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        assert_admin(state, admin);
        state.awaiting_randomness = false;
        state.pending_vrf_nonce = 0;
    }

    public entry fun set_draw_interval(admin: &signer, interval_sec: u64) acquires GlobalState {
        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        assert_admin(state, admin);
        state.min_draw_interval_sec = interval_sec;
    }

    // ==================================================================================
    //                                INTERNAL HELPERS
    // ==================================================================================

    fun pow10(exp: u64): u128 {
        let out: u128 = 1;
        let i = 0;
        while (i < exp) {
            out = out * 10;
            i = i + 1;
        };
        out
    }

    /// Converts an iAsset amount (8 dec) to tickets (micro-USD, 6 dec) using the BASE asset
    /// price registered in PoEL. `price` is scaled as price / 10^decimals.
    /// price_decimals >= 0 => total_dec = price_decimals + 8 >= 8 > TICKET_DECIMALS always.
    fun to_tickets(iasset_amount: u64, price: u128, price_decimals: u16): u128 {
        let total_dec = (price_decimals as u64) + ASSET_DECIMALS;
        math128::mul_div((iasset_amount as u128), price, pow10(total_dec - TICKET_DECIMALS))
    }

    /// Authoritative price: reads the pair_id from PoEL's registry for the asset.
    /// Inherits PoEL's stablecoin handling (USDT_ID sentinel = constant price with timestamp 0)
    /// and prevents the lottery from desyncing from the iAsset.
    /// - Aborts with EORACLE_PRICE_ZERO if the asset is not in PoEL or its price is 0.
    /// - Aborts with EORACLE_STALE if the price is older than MAX_ORACLE_STALENESS_MS.
    fun asset_price_usd(asset: Object<Metadata>): PriceInfo {
        let ap = iAsset::get_asset_price(asset);
        let (value, decimals, ts_ms, _round) = iAsset::deconstruct_asset_price(&ap);

        assert!(value > 0, error::invalid_argument(EORACLE_PRICE_ZERO));
        assert!(decimals > 0 && decimals <= 18, error::invalid_argument(EORACLE_PRICE_ZERO));

        // ts_ms == 0 marks the constant-price sentinel (e.g. USDT), not staleness.
        if (ts_ms > 0) {
            let now = timestamp::now_seconds() * 1000;
            let age = if (ts_ms > now) { 0 } else { now - ts_ms };
            assert!(age <= MAX_ORACLE_STALENESS_MS, error::invalid_argument(EORACLE_STALE));
        };

        PriceInfo { value, decimals, timestamp_ms: ts_ms }
    }

    fun pos_find(pos: &UserPosition, target: address): u64 {
        let len = vector::length(&pos.positions);
        let result = len;
        let i = 0;
        while (i < len) {
            let cur = vector::borrow(&pos.positions, i);
            if (object::object_address(&cur.asset) == target) {
                result = i;
                break
            };
            i = i + 1;
        };
        result
    }

    fun position_upsert(pos: &mut UserPosition, asset: Object<Metadata>, deposit_add: u64, tickets_add: u128) {
        let idx = pos_find(pos, object::object_address(&asset));
        let len = vector::length(&pos.positions);
        if (idx < len) {
            let entry = vector::borrow_mut(&mut pos.positions, idx);
            entry.deposit_amount = entry.deposit_amount + deposit_add;
            entry.tickets = entry.tickets + tickets_add;
        } else {
            vector::push_back(&mut pos.positions, AssetPosition {
                asset,
                deposit_amount: deposit_add,
                tickets: tickets_add
            });
        }
    }

    /// Reduces a user's position by `amount`, returns the tickets removed pro-rata.
    fun position_reduce(pos: &mut UserPosition, asset: Object<Metadata>, amount: u64): u128 {
        let idx = pos_find(pos, object::object_address(&asset));
        let len = vector::length(&pos.positions);
        assert!(idx < len, error::invalid_argument(EINSUFFICIENT_POSITION));
        let entry = vector::borrow_mut(&mut pos.positions, idx);
        assert!(entry.deposit_amount >= amount, error::invalid_argument(EINSUFFICIENT_POSITION));
        let removed = math128::mul_div(entry.tickets, (amount as u128), (entry.deposit_amount as u128));
        entry.deposit_amount = entry.deposit_amount - amount;
        entry.tickets = entry.tickets - removed;
        if (entry.deposit_amount == 0) {
            vector::remove(&mut pos.positions, idx);
        };
        removed
    }

    fun position_is_empty(pos: &UserPosition): bool {
        vector::length(&pos.positions) == 0
    }

    // ==================================================================================
    //                         FENWICK TREE HELPERS (O(log N))
    // ==================================================================================

    fun ensure_participant_id(state: &mut GlobalState, user: address): u64 {
        if (smart_table::contains(&state.user_to_id, user)) {
            *smart_table::borrow(&state.user_to_id, user)
        } else {
            state.next_participant_id = state.next_participant_id + 1;
            let id = state.next_participant_id;
            assert!(id <= FENWICK_SIZE, error::internal(E_FENWICK_FULL));
            smart_table::add(&mut state.user_to_id, user, id);
            smart_table::add(&mut state.id_to_user, id, user);
            id
        }
    }

    fun fenwick_add(tree: &mut SmartTable<u64, u128>, size: u64, idx: u64, delta: u128) {
        if (delta == 0 || idx == 0) return;
        let i = idx;
        while (i <= size) {
            let cur = *smart_table::borrow_with_default(tree, i, &0);
            smart_table::upsert(tree, i, cur + delta);
            let lsb = i ^ (i & (i - 1));
            i = i + lsb;
        };
    }

    fun fenwick_sub(tree: &mut SmartTable<u64, u128>, size: u64, idx: u64, delta: u128) {
        if (delta == 0 || idx == 0) return;
        let i = idx;
        while (i <= size) {
            let cur = *smart_table::borrow_with_default(tree, i, &0);
            let next = if (cur > delta) { cur - delta } else { 0 };
            smart_table::upsert(tree, i, next);
            let lsb = i ^ (i & (i - 1));
            i = i + lsb;
        };
    }

    /// Sum of tickets for ids 1..=idx. Used to publish the winning slot.
    fun fenwick_prefix_sum(tree: &SmartTable<u64, u128>, idx: u64): u128 {
        let sum: u128 = 0;
        let i = idx;
        while (i > 0) {
            sum = sum + *smart_table::borrow_with_default(tree, i, &0);
            i = i & (i - 1);
        };
        sum
    }

    fun fenwick_find_prefix(tree: &SmartTable<u64, u128>, size: u64, target: u128): u64 {
        let bit: u64 = 1;
        while (bit <= size) {
            bit = bit << 1;
        };
        bit = bit >> 1;

        let idx: u64 = 0;
        let rem = target;
        while (bit > 0) {
            let next_idx = idx + bit;
            if (next_idx <= size) {
                let val = *smart_table::borrow_with_default(tree, next_idx, &0);
                if (rem >= val) {
                    rem = rem - val;
                    idx = next_idx;
                };
            };
            bit = bit >> 1;
        };
        idx + 1
    }

    /// Settle a user's pending tickets into active tickets and sync Fenwick tree if needed.
    /// Same pending -> active transition as `activate_pending_batch_internal`
    /// (plus the epoch bump). Keep both in sync.
    fun settle_user_and_sync_tree(state: &mut GlobalState, user: address) {
        let current_epoch = state.current_epoch;
        let to_add: u128 = 0;
        {
            let ut = smart_table::borrow_mut(&mut state.user_tickets, user);
            if (ut.pending_tickets > 0 && current_epoch > ut.pending_epoch) {
                if (ut.in_pending_queue) {
                    to_add = ut.pending_tickets;
                    ut.in_pending_queue = false;
                };
                ut.active_tickets = ut.active_tickets + ut.pending_tickets;
                ut.pending_tickets = 0;
            };
            ut.pending_epoch = current_epoch;
        };
        if (to_add > 0) {
            let id = ensure_participant_id(state, user);
            fenwick_add(&mut state.fenwick_tree, FENWICK_SIZE, id, to_add);
        };
    }

    /// Activates up to `max_count` matured users and drops stale entries. Same transition
    /// as `settle_user_and_sync_tree` for one user; keep both in sync. Scans the whole
    /// queue (append order does not match epoch order) and returns how many matured entries
    /// are still queued: 0 means the Fenwick tree is fully synced with the global counters.
    fun activate_pending_batch_internal(state: &mut GlobalState, max_count: u64): u64 {
        let current_epoch = state.current_epoch;
        let items = state.pending_activation_queue;
        let keep = vector::empty<address>();
        let processed: u64 = 0;
        let matured_left: u64 = 0;
        let i = 0;
        let len = vector::length(&items);

        while (i < len) {
            let user = *vector::borrow(&items, i);
            i = i + 1;

            if (smart_table::contains(&state.user_tickets, user)) {
                let (queued, matured, activated, to_add) = {
                    let ut = smart_table::borrow_mut(&mut state.user_tickets, user);
                    let q = ut.in_pending_queue;
                    let m = q && current_epoch > ut.pending_epoch;
                    let act = m && processed < max_count;
                    let add: u128 = ut.pending_tickets;
                    if (act) {
                        ut.active_tickets = ut.active_tickets + add;
                        ut.pending_tickets = 0;
                        ut.pending_epoch = current_epoch;
                        ut.in_pending_queue = false;
                    };
                    (q, m, act, add)
                };

                if (activated) {
                    if (to_add > 0) {
                        let id = ensure_participant_id(state, user);
                        fenwick_add(&mut state.fenwick_tree, FENWICK_SIZE, id, to_add);
                    };
                    processed = processed + 1;
                } else if (matured) {
                    matured_left = matured_left + 1;
                    vector::push_back(&mut keep, user);
                } else if (queued) {
                    vector::push_back(&mut keep, user);
                };
            };
        };

        state.pending_activation_queue = keep;
        matured_left
    }

    fun get_settled_tickets(current_epoch: u64, ut: &UserTicketState): (u128, u128) {
        if (ut.pending_tickets > 0 && current_epoch > ut.pending_epoch) {
            (ut.active_tickets + ut.pending_tickets, 0)
        } else {
            (ut.active_tickets, ut.pending_tickets)
        }
    }

    /// Splits `rm` between the active and pending buckets pro-rata to the user's split.
    fun split_removal(rm: u128, user_active: u128, user_pending: u128): (u128, u128) {
        let total = user_active + user_pending;
        if (total == 0 || rm == 0) return (0, 0);
        let ra = math128::mul_div(rm, user_active, total);
        let rp = rm - ra;
        (ra, rp)
    }

    /// O(1) Scalable Round Rollover: Global tickets rollover in constant time without looping over users.
    fun rollover_round(state: &mut GlobalState) {
        state.total_tickets_active = state.total_tickets_active + state.total_tickets_pending;
        state.total_tickets_pending = 0;
        state.current_epoch = state.current_epoch + 1;
        event::emit<RoundRolledOver>(RoundRolledOver {
            new_epoch: state.current_epoch,
            activated_tickets: state.total_tickets_active,
        });
    }

    /// Picks a ticket-weighted winner in O(log N) using the Fenwick Tree.
    /// Picks a ticket-weighted winner and returns (winner, winning_index, winner_start, winner_tickets)
    /// so the event publishes the winning slot and anyone can check
    /// start <= index < start + tickets.
    fun pick_winner(state: &GlobalState, random_number: u256): (address, u128, u128, u128) {
        assert!(state.total_tickets_active > 0 && state.next_participant_id > 0, error::invalid_argument(ENO_ACTIVE_TICKETS));
        let winning_index = ((random_number % (state.total_tickets_active as u256)) as u128);
        let winner_id = fenwick_find_prefix(&state.fenwick_tree, state.next_participant_id, winning_index);
        assert!(smart_table::contains(&state.id_to_user, winner_id), error::invalid_argument(ENO_ACTIVE_TICKETS));
        let winner = *smart_table::borrow(&state.id_to_user, winner_id);
        let start = if (winner_id > 1) {
            fenwick_prefix_sum(&state.fenwick_tree, winner_id - 1)
        } else {
            0
        };
        let tickets = if (smart_table::contains(&state.user_tickets, winner)) {
            smart_table::borrow(&state.user_tickets, winner).active_tickets
        } else {
            0
        };
        (winner, winning_index, start, tickets)
    }

    /// Pays the prize from prize_pool (PoEL yield), never from user principal.
    /// Payout is capped by prize_pool so accounting imbalances can never drain user deposits.
    /// Guarded by prize_pool > 0: coin::balance aborts if the vault has no SupraCoin CoinStore yet.
    fun pay_prize(state: &mut GlobalState, winner: address): u64 {
        if (state.prize_pool == 0) return 0;

        let balance = coin::balance<SupraCoin>(state.vault_address);
        let payout = if (state.prize_pool < balance) state.prize_pool else balance;
        state.prize_pool = state.prize_pool - payout;

        if (payout > 0) {
            let lottery_signer = account::create_signer_with_capability(&state.treasury_cap);
            let coins = coin::withdraw<SupraCoin>(&lottery_signer, payout);
            let fa = coin::coin_to_fungible_asset<SupraCoin>(coins);
            primary_fungible_store::deposit(winner, fa);
        };
        payout
    }

    /// Deposit accounting: positions, total principal, vault assets, pending tickets, and event.
    /// Based on the ACTUAL received amount (balance delta), not the input parameter:
    /// remains valid even if the buffer exchange returns a different nominal amount.
    fun register_deposit(
        state: &mut GlobalState,
        user: address,
        asset: Object<Metadata>,
        received: u64,
        tickets: u128
    ) {
        assert!(received > 0, error::invalid_argument(EZERO_AMOUNT));

        assert!(tickets >= MIN_TICKETS_PER_DEPOSIT, error::invalid_argument(E_DEPOSIT_TOO_SMALL));

        if (!smart_table::contains(&state.user_positions, user)) {
            smart_table::add(&mut state.user_positions, user, UserPosition {
                positions: vector::empty(),
            });
        };
        let pos = smart_table::borrow_mut(&mut state.user_positions, user);
        position_upsert(pos, asset, received, tickets);

        // Track total principal deposited for this asset
        let cur_dep = *smart_table::borrow_with_default(&state.total_deposited_per_asset, asset, &0);
        smart_table::upsert(&mut state.total_deposited_per_asset, asset, cur_dep + received);

        // Track asset so harvest() can iterate over it (PoEL aborts if vault has no internal entry).
        if (!smart_table::contains(&state.vault_assets, asset)) {
            smart_table::add(&mut state.vault_assets, asset, true);
        };

        // Ensure participant has a Fenwick ID and settle any matured tickets
        ensure_participant_id(state, user);
        let current_epoch = state.current_epoch;
        if (!smart_table::contains(&state.user_tickets, user)) {
            smart_table::add(&mut state.user_tickets, user, UserTicketState {
                active_tickets: 0,
                pending_tickets: 0,
                pending_epoch: current_epoch,
                in_pending_queue: false,
            });
        };
        settle_user_and_sync_tree(state, user);

        let user_tickets = smart_table::borrow_mut(&mut state.user_tickets, user);
        user_tickets.pending_tickets = user_tickets.pending_tickets + tickets;
        if (!user_tickets.in_pending_queue) {
            user_tickets.in_pending_queue = true;
            vector::push_back(&mut state.pending_activation_queue, user);
        };
        state.total_tickets_pending = state.total_tickets_pending + tickets;

        event::emit<Deposited>(Deposited {
            user,
            asset,
            amount: received,
            tickets,
        });
    }

    // ==================================================================================
    //                              USER ACTIONS (DEPOSIT)
    // ==================================================================================

    /// Deposits an iAsset already held by the user (PoEL collateral asset).
    public entry fun deposit_iasset(account: &signer, iasset_metadata: Object<Metadata>, amount: u64) acquires GlobalState {
        assert!(amount > 0, error::invalid_argument(EZERO_AMOUNT));
        let fa = primary_fungible_store::withdraw(account, iasset_metadata, amount);
        deposit_fa_for(signer::address_of(account), fa);
    }

    /// Deposits an iAsset FungibleAsset on behalf of `beneficiary`.
    /// Allows external routers (e.g., ZAP/Swap routers) to compose into the lottery.
    public fun deposit_fa_for(beneficiary: address, iasset_fa: FungibleAsset) acquires GlobalState {
        let iasset_metadata = fungible_asset::metadata_from_asset(&iasset_fa);
        let amount = fungible_asset::amount(&iasset_fa);
        assert!(amount > 0, error::invalid_argument(EZERO_AMOUNT));

        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        let vault_address = state.vault_address;

        let bal_before = primary_fungible_store::balance(vault_address, iasset_metadata);
        primary_fungible_store::deposit(vault_address, iasset_fa);
        let received = primary_fungible_store::balance(vault_address, iasset_metadata) - bal_before;

        // Authoritative price (aborts if asset is missing in PoEL or price is zero/stale).
        let price = asset_price_usd(iasset_metadata);
        let tickets = to_tickets(received, price.value, price.decimals);

        register_deposit(state, beneficiary, iasset_metadata, received, tickets);
    }

    // ==================================================================================
    //                             USER ACTIONS (WITHDRAW)
    // ==================================================================================

    /// Instant pro-rata withdrawal of iAsset. Tickets are reduced pro-rata
    /// across active and pending buckets following the global accrual rule.
    public entry fun withdraw_iasset(account: &signer, iasset_metadata: Object<Metadata>, amount: u64) acquires GlobalState {
        assert!(amount > 0, error::invalid_argument(EZERO_AMOUNT));
        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        assert!(!state.awaiting_randomness, error::invalid_argument(EWITHDRAWALS_LOCKED));

        let user = signer::address_of(account);

        assert!(
            smart_table::contains(&state.user_positions, user),
            error::invalid_argument(EINSUFFICIENT_POSITION)
        );
        let removed_tickets = {
            let pos = smart_table::borrow_mut(&mut state.user_positions, user);
            position_reduce(pos, iasset_metadata, amount)
        };

        // Reduce total deposited principal tracking
        let cur_dep = *smart_table::borrow_with_default(&state.total_deposited_per_asset, iasset_metadata, &0);
        if (cur_dep >= amount) {
            smart_table::upsert(&mut state.total_deposited_per_asset, iasset_metadata, cur_dep - amount);
        };

        // Ticket removal with lazy settlement + Fenwick tree sync
        assert!(smart_table::contains(&state.user_tickets, user), error::invalid_argument(EINSUFFICIENT_POSITION));
        settle_user_and_sync_tree(state, user);

        let (ra, rp, no_tickets) = {
            let ut = smart_table::borrow_mut(&mut state.user_tickets, user);
            let (r_active, r_pending) = split_removal(removed_tickets, ut.active_tickets, ut.pending_tickets);
            let ra = if (r_active > ut.active_tickets) ut.active_tickets else r_active;
            let rp = if (r_pending > ut.pending_tickets) ut.pending_tickets else r_pending;

            ut.active_tickets = ut.active_tickets - ra;
            ut.pending_tickets = ut.pending_tickets - rp;
            (ra, rp, ut.active_tickets == 0 && ut.pending_tickets == 0)
        };

        if (ra > 0 && smart_table::contains(&state.user_to_id, user)) {
            let id = *smart_table::borrow(&state.user_to_id, user);
            fenwick_sub(&mut state.fenwick_tree, FENWICK_SIZE, id, ra);
        };

        state.total_tickets_active = state.total_tickets_active - ra;
        state.total_tickets_pending = state.total_tickets_pending - rp;

        let is_empty = {
            let pos = smart_table::borrow(&state.user_positions, user);
            position_is_empty(pos)
        };
        if (is_empty) {
            smart_table::remove(&mut state.user_positions, user);
        };
        if (is_empty && no_tickets) {
            smart_table::remove(&mut state.user_tickets, user);
        };

        let lottery_signer = account::create_signer_with_capability(&state.treasury_cap);
        let fa = primary_fungible_store::withdraw(&lottery_signer, iasset_metadata, amount);
        primary_fungible_store::deposit(user, fa);

        event::emit<WithdrawCompleted>(WithdrawCompleted { user, asset: iasset_metadata, amount, tickets_removed: removed_tickets });
    }

    /// Permissionless keeper helper to sync matured pending tickets into the Fenwick Tree in batches.
    public entry fun activate_pending_tickets(max_count: u64) acquires GlobalState {
        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        activate_pending_batch_internal(state, max_count);
    }

    // ==================================================================================
    //                     FLASH LOAN VAULT HOOKS (FRIEND: flash_loan)
    // ==================================================================================

    public(friend) fun flash_withdraw(
        iasset_metadata: Object<Metadata>,
        amount: u64
    ): FungibleAsset acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        let lottery_signer = account::create_signer_with_capability(&state.treasury_cap);
        primary_fungible_store::withdraw(&lottery_signer, iasset_metadata, amount)
    }

    public(friend) fun flash_deposit(fa: FungibleAsset) acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        primary_fungible_store::deposit(state.vault_address, fa);
    }

    // ==================================================================================
    //                     HARVEST, DRAW & VRF (PERMISSIONLESS KEEPERS)
    // ==================================================================================

    /// harvest(): OPTIONAL. Checkpoints rewards per asset and claims if claimable.
    /// Not required for draw() to work (draw() runs its own checkpoint+claim+withdraw).
    /// Useful only to claim early so rewards mature before the next draw.
    /// PoEL aborts if allocated_rewards == 0, so we check before calling claim_rewards.
    public entry fun harvest() acquires GlobalState {
        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        assert!(!state.awaiting_randomness, error::invalid_argument(EVRF_NOT_EXPECTED));

        let vault_address = state.vault_address;
        let lottery_signer = account::create_signer_with_capability(&state.treasury_cap);

        checkpoint_vault_rewards(&lottery_signer, &state.vault_assets);

        let rewards = iAsset::get_user_rewards(vault_address);
        let (allocated, _withdrawable, _epoch, _ts, _withdrawn) = iAsset::deconstruct_user_rewards(&rewards);
        if (allocated > 0) {
            poel::claim_rewards(&lottery_signer);
            state.last_harvest_claim_epoch = framework_epoch();
            event::emit<HarvestClaimed>(HarvestClaimed { epoch: state.last_harvest_claim_epoch });
        };
    }

    /// Checkpoints the vault's PoEL reward index for each asset touched by the vault.
    fun checkpoint_vault_rewards(lottery_signer: &signer, vault_assets: &SmartTable<Object<Metadata>, bool>) {
        let assets = smart_table::keys(vault_assets);
        let len = vector::length(&assets);
        let i = 0;
        while (i < len) {
            let asset = *vector::borrow(&assets, i);
            poel::update_rewards(lottery_signer, asset);
            i = i + 1;
        };
    }

    /// draw(): COMPLETES THE FULL CYCLE in a single keeper call.
    /// Sequence: checkpoint -> claim -> withdraw -> VRF request.
    /// Never aborts due to zero rewards (a draw without rewards simply rolls the round).
    public entry fun draw() acquires GlobalState {
        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        assert!(!state.awaiting_randomness, error::invalid_argument(EVRF_NOT_EXPECTED));
        assert!(
            state.total_tickets_active > 0 || state.total_tickets_pending > 0,
            error::invalid_argument(ENO_ACTIVE_TICKETS)
        );
        assert!(
            timestamp::now_seconds() >= state.last_draw_ts + state.min_draw_interval_sec,
            error::invalid_argument(EDRAW_TOO_EARLY)
        );

        // Sync any matured pending tickets into the Fenwick Tree before drawing
        let remaining_matured = activate_pending_batch_internal(state, MAX_DRAW_ACTIVATION_BATCH);
        assert!(remaining_matured == 0, error::invalid_state(E_PENDING_ACTIVATION_REMAINING));

        let vault_address = state.vault_address;
        let lottery_signer = account::create_signer_with_capability(&state.treasury_cap);

        // (a) Checkpoint reward index per asset so draw() is self-sufficient.
        checkpoint_vault_rewards(&lottery_signer, &state.vault_assets);

        // (b) Claim if allocated > 0 (PoEL aborts with ENO_ALLOCATED_REWARDS if 0).
        let rewards = iAsset::get_user_rewards(vault_address);
        let (allocated, _w1, _e1, _ts1, _wd1) = iAsset::deconstruct_user_rewards(&rewards);
        if (allocated > 0) {
            poel::claim_rewards(&lottery_signer);
            state.last_harvest_claim_epoch = framework_epoch();
            event::emit<HarvestClaimed>(HarvestClaimed { epoch: state.last_harvest_claim_epoch });
        };

        // (c) Withdraw matured rewards (requires withdrawable > 0 and lockup cycle elapsed).
        let rewards2 = iAsset::get_user_rewards(vault_address);
        let (_a2, withdrawable, _e2, _ts2, _wd2) = iAsset::deconstruct_user_rewards(&rewards2);
        if (withdrawable > 0 && iAsset::is_reward_withdrawable(vault_address)) {
            poel::withdraw_rewards(&lottery_signer);
            state.prize_pool = state.prize_pool + withdrawable;
        };

        state.last_draw_ts = timestamp::now_seconds();

        // First epoch (only pending tickets): roll over to activate tickets for the next round.
        if (state.total_tickets_active == 0) {
            rollover_round(state);
            return
        };

        event::emit<DrawRequested>(DrawRequested { epoch: state.current_epoch, prize_pool: state.prize_pool });

        let permit = option::borrow(&state.vrf_permit);
        let nonce = dvrf_manager::request_randomness<LotteryClient>(
            permit,
            string::utf8(b"fulfill_randomness")
        );
        // Bind nonce to protect against stale or foreign callbacks.
        state.pending_vrf_nonce = nonce;
        state.awaiting_randomness = true;
    }

    /// Supra dVRF callback with cryptographic proof.
    /// Processes only the active pending_vrf_nonce to prevent replays, stale callbacks, and spam.
    public entry fun fulfill_randomness(
        nonce: u64,
        message: vector<u8>,
        signature: vector<u8>,
        caller_address: address,
        rng_count: u8,
        client_seed: u64
    ) acquires GlobalState {
        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);

        // Ignore anything that is not the active pending request.
        if (nonce == 0 || nonce != state.pending_vrf_nonce) return;

        let random_numbers = dvrf_manager::verify_supra_callback<LotteryClient>(nonce, message, signature, caller_address, rng_count, client_seed);
        assert!(vector::length(&random_numbers) >= 1, error::invalid_argument(EVRF_NOT_EXPECTED));

        assert!(state.awaiting_randomness, error::invalid_argument(EVRF_NOT_EXPECTED));
        state.awaiting_randomness = false;
        state.pending_vrf_nonce = 0;

        if (state.total_tickets_active > 0) {
            let random_number = *vector::borrow(&random_numbers, 0);
            let total_active = state.total_tickets_active;
            let (winner, winning_index, winner_start, winner_tickets) = pick_winner(state, random_number);
            let prize = pay_prize(state, winner);
            event::emit<WinnerSelected>(WinnerSelected {
                epoch: state.current_epoch,
                winner,
                prize,
                random_number,
                winning_index,
                total_tickets_active: total_active,
                winner_start,
                winner_tickets,
            });
        };

        rollover_round(state);
    }

    // ==================================================================================
    //                                    VIEWS
    // ==================================================================================

    #[view]
    public fun get_lottery_state(): (u64, u128, u128, bool, bool, u64, u64) acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        (
            state.current_epoch,
            state.total_tickets_active,
            state.total_tickets_pending,
            state.awaiting_randomness,
            state.flash_loans_enabled,
            state.last_harvest_claim_epoch,
            state.prize_pool,
        )
    }

    #[view]
    public fun get_user_tickets(user: address): (u128, u128) acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        if (!smart_table::contains(&state.user_tickets, user)) {
            return (0, 0)
        };
        let ut = smart_table::borrow(&state.user_tickets, user);
        get_settled_tickets(state.current_epoch, ut)
    }

    #[view]
    public fun get_user_positions(user: address): (vector<Object<Metadata>>, vector<u64>, vector<u128>) acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        if (!smart_table::contains(&state.user_positions, user)) {
            return (vector::empty(), vector::empty(), vector::empty())
        };
        let pos = smart_table::borrow(&state.user_positions, user);
        let assets = vector::empty<Object<Metadata>>();
        let amounts = vector::empty<u64>();
        let tickets = vector::empty<u128>();
        let len = vector::length(&pos.positions);
        let i = 0;
        while (i < len) {
            let e = vector::borrow(&pos.positions, i);
            vector::push_back(&mut assets, e.asset);
            vector::push_back(&mut amounts, e.deposit_amount);
            vector::push_back(&mut tickets, e.tickets);
            i = i + 1;
        };
        (assets, amounts, tickets)
    }

    /// Vault assets registered in PoEL (source of truth for the UI).
    #[view]
    public fun get_supported_assets(): vector<Object<Metadata>> {
        iAsset::get_assets()
    }

    /// Assets with their current PoEL price (scaled price + decimals).
    #[view]
    public fun get_all_supported_assets_with_prices(): (vector<Object<Metadata>>, vector<u128>, vector<u16>, vector<string::String>) {
        let assets = iAsset::get_assets();
        let len = vector::length(&assets);
        let prices = vector::empty<u128>();
        let decimals = vector::empty<u16>();
        let symbols = vector::empty<string::String>();
        let i = 0;
        while (i < len) {
            let asset = *vector::borrow(&assets, i);
            let ap = iAsset::get_asset_price(asset);
            let (value, dec, _ts, _round) = iAsset::deconstruct_asset_price(&ap);
            vector::push_back(&mut prices, value);
            vector::push_back(&mut decimals, dec);
            vector::push_back(&mut symbols, fungible_asset::symbol(asset));
            i = i + 1;
        };
        (assets, prices, decimals, symbols)
    }

    #[view]
    public fun get_vault_address(): address acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        state.vault_address
    }

    #[view]
    public fun get_draw_schedule(): (u64, u64, u64) acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        (state.last_draw_ts, state.min_draw_interval_sec, state.last_draw_ts + state.min_draw_interval_sec)
    }

    #[view]
    public fun can_harvest(): bool acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        if (state.awaiting_randomness) return false;
        let rewards = iAsset::get_user_rewards(state.vault_address);
        let (allocated, _withdrawable, _epoch, _ts, _withdrawn) = iAsset::deconstruct_user_rewards(&rewards);
        allocated > 0
    }

    #[view]
    public fun can_draw(): bool acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        // draw() performs its own harvest without aborting on zero rewards,
        // and rolls over pending tickets in Epoch 1 if total_tickets_active == 0.
        !state.awaiting_randomness
            && timestamp::now_seconds() >= state.last_draw_ts + state.min_draw_interval_sec
            && (state.total_tickets_active > 0 || state.total_tickets_pending > 0)
    }

    #[view]
    public fun preview_tickets(iasset_metadata: Object<Metadata>, amount: u64): u128 acquires GlobalState {
        let _ = borrow_global<GlobalState>(@no_loss_lottery);
        let price = asset_price_usd(iasset_metadata);
        to_tickets(amount, price.value, price.decimals)
    }

    #[view]
    public fun get_win_probability_bps(user: address): u64 acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        if (state.total_tickets_active == 0) return 0;
        let (active, _) = if (smart_table::contains(&state.user_tickets, user)) {
            let ut = smart_table::borrow(&state.user_tickets, user);
            get_settled_tickets(state.current_epoch, ut)
        } else {
            (0, 0)
        };
        let num = math128::mul_div(active, 10000, state.total_tickets_active);
        if (num >= 10000) { 10000 } else { (num as u64) }
    }

    #[view]
    public fun get_tvl(): (vector<Object<Metadata>>, vector<u64>, vector<string::String>) acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        let assets = iAsset::get_assets();
        let len = vector::length(&assets);
        let balances = vector::empty<u64>();
        let symbols = vector::empty<string::String>();
        let i = 0;
        while (i < len) {
            let asset = *vector::borrow(&assets, i);
            let bal = primary_fungible_store::balance(state.vault_address, asset);
            vector::push_back(&mut balances, bal);
            vector::push_back(&mut symbols, fungible_asset::symbol(asset));
            i = i + 1;
        };
        (assets, balances, symbols)
    }

    /// Number of registered participants in the Fenwick Tree.
    #[view]
    public fun get_participant_count(): u64 acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        state.next_participant_id
    }

    #[view]
    public fun is_awaiting_randomness(): bool acquires GlobalState {
        borrow_global<GlobalState>(@no_loss_lottery).awaiting_randomness
    }

    /// Vault SUPRA balance split: prize_pool (rewards) vs fee surplus.
    #[view]
    public fun get_prize_accounting(): (u64, u64) acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        let supra_balance = coin::balance<SupraCoin>(state.vault_address);
        (state.prize_pool, supra_balance)
    }

    #[view]
    public fun is_admin(addr: address): bool acquires GlobalState {
        borrow_global<GlobalState>(@no_loss_lottery).admin == addr
    }

    #[view]
    public fun is_flash_loans_enabled(): bool acquires GlobalState {
        borrow_global<GlobalState>(@no_loss_lottery).flash_loans_enabled
    }

    #[view]
    public fun get_vault_asset_balance(iasset_metadata: Object<Metadata>): u64 acquires GlobalState {
        let state = borrow_global<GlobalState>(@no_loss_lottery);
        primary_fungible_store::balance(state.vault_address, iasset_metadata)
    }

    // ==================================================================================
    //                                     UNIT TESTS
    // ==================================================================================

    #[test]
    fun test_fenwick_tree_prefix_selection() {
        let tree = smart_table::new<u64, u128>();
        let size = 4;
        fenwick_add(&mut tree, size, 1, 100);
        fenwick_add(&mut tree, size, 2, 250);
        fenwick_add(&mut tree, size, 3, 50);
        fenwick_add(&mut tree, size, 4, 600);

        assert!(fenwick_find_prefix(&tree, size, 0) == 1, 1);
        assert!(fenwick_find_prefix(&tree, size, 99) == 1, 2);
        assert!(fenwick_find_prefix(&tree, size, 100) == 2, 3);
        assert!(fenwick_find_prefix(&tree, size, 349) == 2, 4);
        assert!(fenwick_find_prefix(&tree, size, 350) == 3, 5);
        assert!(fenwick_find_prefix(&tree, size, 399) == 3, 6);
        assert!(fenwick_find_prefix(&tree, size, 400) == 4, 7);
        assert!(fenwick_find_prefix(&tree, size, 999) == 4, 8);

        fenwick_sub(&mut tree, size, 2, 250);
        assert!(fenwick_find_prefix(&tree, size, 100) == 3, 9);
        assert!(fenwick_find_prefix(&tree, size, 149) == 3, 10);
        assert!(fenwick_find_prefix(&tree, size, 150) == 4, 11);

        smart_table::destroy(tree);
    }

    #[test(admin = @no_loss_lottery, fw = @supra_framework)]
    fun test_redeposit_after_full_withdraw_and_pick_winner(
        admin: &signer,
        fw: &signer
    ) acquires GlobalState {
        account::create_account_for_test(@no_loss_lottery);
        timestamp::set_time_has_started_for_testing(fw);
        timestamp::update_global_time_for_test_secs(1_000_000);

        let (lottery_signer, treasury_cap) = account::create_resource_account(admin, SEED);
        let vault_address = signer::address_of(&lottery_signer);

        let (ctor, _) = supra_framework::fungible_asset::create_test_token(admin);
        supra_framework::primary_fungible_store::init_test_metadata_with_primary_store_enabled(&ctor);
        let asset = object::address_to_object<Metadata>(object::address_from_constructor_ref(&ctor));

        move_to(admin, GlobalState {
            admin: @HOGL,
            pending_admin: @0x0,
            vault_address,
            treasury_cap,
            vrf_permit: option::none(),
            current_epoch: 1,
            total_tickets_active: 0,
            total_tickets_pending: 0,
            awaiting_randomness: false,
            pending_vrf_nonce: 0,
            flash_loans_enabled: true,
            last_harvest_claim_epoch: 0,
            prize_pool: 0,
            min_draw_interval_sec: DEFAULT_DRAW_INTERVAL_SEC,
            last_draw_ts: timestamp::now_seconds(),
            user_tickets: smart_table::new(),
            user_positions: smart_table::new(),
            next_participant_id: 0,
            user_to_id: smart_table::new(),
            id_to_user: smart_table::new(),
            fenwick_tree: smart_table::new(),
            pending_activation_queue: vector::empty(),
            vault_assets: smart_table::new(),
            total_deposited_per_asset: smart_table::new(),
        });

        let user_a = @0xAAA1;
        let user_b = @0xBBB2;
        account::create_account_for_test(user_a);
        account::create_account_for_test(user_b);

        {
            let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
            register_deposit(state, user_a, asset, 100_000_000, 2_000_000);
            register_deposit(state, user_b, asset, 100_000_000, 3_000_000);
            rollover_round(state);
            activate_pending_batch_internal(state, 10);
            assert!(state.total_tickets_active == 5_000_000, 1);

            // Simulate user_a full withdrawal
            let pos = smart_table::borrow_mut(&mut state.user_positions, user_a);
            let rm = position_reduce(pos, asset, 100_000_000);
            assert!(rm == 2_000_000, 2);
            smart_table::remove(&mut state.user_positions, user_a);
            smart_table::remove(&mut state.user_tickets, user_a);
            let id_a = *smart_table::borrow(&state.user_to_id, user_a);
            fenwick_sub(&mut state.fenwick_tree, FENWICK_SIZE, id_a, 2_000_000);
            state.total_tickets_active = state.total_tickets_active - 2_000_000;

            // User_a redeposits and rolls over
            register_deposit(state, user_a, asset, 200_000_000, 4_000_000);
            rollover_round(state);
            activate_pending_batch_internal(state, 10);
            assert!(state.total_tickets_active == 7_000_000, 3);

            // User_a can win again (indices 0..1_999_999? No, user_a is id 1 with 4_000_000, user_b is id 2 with 3_000_000)
            let (w0, _, _, _) = pick_winner(state, 0);
            assert!(w0 == user_a, 4);
            let (w1, _, _, _) = pick_winner(state, 3_999_999);
            assert!(w1 == user_a, 5);
            let (w2, _, _, _) = pick_winner(state, 4_000_000);
            assert!(w2 == user_b, 6);
            let (w3, _, _, _) = pick_winner(state, 6_999_999);
            assert!(w3 == user_b, 7);
        };
    }

    #[test(admin = @no_loss_lottery, fw = @supra_framework)]
    #[expected_failure(abort_code = 65558, location = Self)]
    fun test_reject_dust_deposit_below_minimum(
        admin: &signer,
        fw: &signer
    ) acquires GlobalState {
        account::create_account_for_test(@no_loss_lottery);
        timestamp::set_time_has_started_for_testing(fw);
        let (lottery_signer, treasury_cap) = account::create_resource_account(admin, SEED);
        let vault_address = signer::address_of(&lottery_signer);
        let (ctor, _) = supra_framework::fungible_asset::create_test_token(admin);
        supra_framework::primary_fungible_store::init_test_metadata_with_primary_store_enabled(&ctor);
        let asset = object::address_to_object<Metadata>(object::address_from_constructor_ref(&ctor));

        move_to(admin, GlobalState {
            admin: @HOGL,
            pending_admin: @0x0,
            vault_address,
            treasury_cap,
            vrf_permit: option::none(),
            current_epoch: 1,
            total_tickets_active: 0,
            total_tickets_pending: 0,
            awaiting_randomness: false,
            pending_vrf_nonce: 0,
            flash_loans_enabled: true,
            last_harvest_claim_epoch: 0,
            prize_pool: 0,
            min_draw_interval_sec: DEFAULT_DRAW_INTERVAL_SEC,
            last_draw_ts: 0,
            user_tickets: smart_table::new(),
            user_positions: smart_table::new(),
            next_participant_id: 0,
            user_to_id: smart_table::new(),
            id_to_user: smart_table::new(),
            fenwick_tree: smart_table::new(),
            pending_activation_queue: vector::empty(),
            vault_assets: smart_table::new(),
            total_deposited_per_asset: smart_table::new(),
        });

        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        register_deposit(state, @0xCAFE, asset, 1, 0);
    }

    /// Regression: updates must use a fixed bound. With the old growing `size`, node 4 held
    /// only the last user's tickets and the query returned ids that do not exist.
    #[test]
    fun test_fenwick_growth_matches_fixed_bound() {
        let tree = smart_table::new<u64, u128>();
        let n: u64 = 4;
        let i: u64 = 1;
        while (i <= n) {
            fenwick_add(&mut tree, FENWICK_SIZE, i, 10);
            i = i + 1;
        };

        // 4 users x 10 tickets, queried with the real count (as pick_winner does).
        assert!(fenwick_prefix_sum(&tree, 4) == 40, 1);
        assert!(fenwick_find_prefix(&tree, n, 0) == 1, 2);
        assert!(fenwick_find_prefix(&tree, n, 9) == 1, 3);
        assert!(fenwick_find_prefix(&tree, n, 10) == 2, 4);
        assert!(fenwick_find_prefix(&tree, n, 20) == 3, 5);
        assert!(fenwick_find_prefix(&tree, n, 30) == 4, 6);
        assert!(fenwick_find_prefix(&tree, n, 39) == 4, 7);

        smart_table::destroy(tree);
    }

    /// Regression: the queue scan must reach matured entries even when newer, not-yet-matured
    /// entries sit at the end (the old scan stopped after `max_count` from the back).
    #[test(admin = @no_loss_lottery, fw = @supra_framework)]
    fun test_batch_activates_matured_behind_new_entries(admin: &signer, fw: &signer) acquires GlobalState {
        account::create_account_for_test(@no_loss_lottery);
        timestamp::set_time_has_started_for_testing(fw);
        timestamp::update_global_time_for_test_secs(1_000_000);

        let (lottery_signer, treasury_cap) = account::create_resource_account(admin, SEED);
        let vault_address = signer::address_of(&lottery_signer);
        let (ctor, _) = supra_framework::fungible_asset::create_test_token(admin);
        supra_framework::primary_fungible_store::init_test_metadata_with_primary_store_enabled(&ctor);
        let asset = object::address_to_object<Metadata>(object::address_from_constructor_ref(&ctor));

        move_to(admin, GlobalState {
            admin: @HOGL,
            pending_admin: @0x0,
            vault_address,
            treasury_cap,
            vrf_permit: option::none(),
            current_epoch: 1,
            total_tickets_active: 0,
            total_tickets_pending: 0,
            awaiting_randomness: false,
            pending_vrf_nonce: 0,
            flash_loans_enabled: true,
            last_harvest_claim_epoch: 0,
            prize_pool: 0,
            min_draw_interval_sec: DEFAULT_DRAW_INTERVAL_SEC,
            last_draw_ts: timestamp::now_seconds(),
            user_tickets: smart_table::new(),
            user_positions: smart_table::new(),
            next_participant_id: 0,
            user_to_id: smart_table::new(),
            id_to_user: smart_table::new(),
            fenwick_tree: smart_table::new(),
            pending_activation_queue: vector::empty(),
            vault_assets: smart_table::new(),
            total_deposited_per_asset: smart_table::new(),
        });

        let user_a = @0xAAA1;
        let user_b = @0xBBB2;
        let user_c = @0xCCC3;
        account::create_account_for_test(user_a);
        account::create_account_for_test(user_b);
        account::create_account_for_test(user_c);

        let state = borrow_global_mut<GlobalState>(@no_loss_lottery);
        register_deposit(state, user_a, asset, 100_000_000, 2_000_000);
        register_deposit(state, user_b, asset, 100_000_000, 3_000_000);
        rollover_round(state); // epoch 2: a and b become matured
        assert!(state.total_tickets_active == 5_000_000, 1);

        // Long tail of entries that are not matured yet (duplicates are fine: the point is
        // that the scan does not stop before the front of the queue).
        register_deposit(state, user_c, asset, 100_000_000, 1_000_000);
        let i = 0;
        while (i < 200) {
            vector::push_back(&mut state.pending_activation_queue, user_c);
            i = i + 1;
        };
        assert!(vector::length(&state.pending_activation_queue) == 203, 2);

        let remaining = activate_pending_batch_internal(state, 10);
        assert!(remaining == 0, 3);
        assert!(fenwick_prefix_sum(&state.fenwick_tree, state.next_participant_id) == 5_000_000, 4);
        assert!(vector::length(&state.pending_activation_queue) == 201, 5);
    }
}