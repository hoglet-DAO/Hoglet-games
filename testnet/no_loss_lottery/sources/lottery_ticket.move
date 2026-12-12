/// Soulbound lottery ticket NFT minted on a wallet's first lottery deposit.
/// The token URI points at the game API, which renders pending/in-play tickets
/// from the lottery views. The NFT itself is static: no counter updates on-chain.
module no_loss_lottery::lottery_ticket {
    friend no_loss_lottery::no_loss_lottery;

    use std::signer;
    use std::string::{Self, String};
    use std::option;
    use std::error;
    use std::table::{Self, Table};
    use aptos_std::string_utils;
    use supra_framework::object::{Self, ExtendRef};
    use supra_framework::timestamp;
    use supra_framework::event;
    use aptos_token_objects::collection;
    use aptos_token_objects::token;

    /// Mainnet metadata endpoint. The testnet copy uses `/testnet/`.
    const METADATA_BASE_URI: vector<u8> = b"https://game.hoglet.xyz/api/lottery-ticket/testnet/";
    const COLLECTION_NAME: vector<u8> = b"HOGLET Lottery Ticket";
    const COLLECTION_DESCRIPTION: vector<u8> = b"HOGLET no-loss lottery ticket.";
    const TOKEN_DESCRIPTION: vector<u8> = b"HOGLET lottery ticket. Pending and in-play tickets are read live from the contract.";

    const E_NOT_INITIALIZED: u64 = 1;
    const E_ALREADY_MINTED: u64 = 2;

    struct PassportCollection has key {
        creator_extend_ref: ExtendRef,
        collection_name: String,
    }

    struct PassportRegistry has key {
        passports: Table<address, address>,
        minted: u64,
        enabled: bool,
    }

    struct Passport has key {
        wallet: address,
        minted_at: u64,
    }

    #[event]
    struct PassportMinted has drop, store {
        wallet: address,
        passport: address,
    }

    /// Creates the collection and registry at the vault (the NFT creator account).
    /// Idempotent; the lottery admin calls this once after the upgrade.
    public(friend) fun init_collection(passport_signer: &signer) {
        let passport_account = signer::address_of(passport_signer);

        if (!exists<PassportCollection>(passport_account)) {
            let creator_constructor = object::create_object(passport_account);
            let transfer_ref = object::generate_transfer_ref(&creator_constructor);
            object::disable_ungated_transfer(&transfer_ref);
            let creator_extend_ref = object::generate_extend_ref(&creator_constructor);
            let creator_signer = object::generate_signer(&creator_constructor);

            let collection_name = string::utf8(COLLECTION_NAME);
            collection::create_unlimited_collection(
                &creator_signer,
                string::utf8(COLLECTION_DESCRIPTION),
                collection_name,
                option::none(),
                string::utf8(b""),
            );

            move_to(passport_signer, PassportCollection {
                creator_extend_ref,
                collection_name,
            });
        };

        if (!exists<PassportRegistry>(passport_account)) {
            move_to(passport_signer, PassportRegistry {
                passports: table::new(),
                minted: 0,
                enabled: true,
            });
        };
    }

    /// Called by the lottery after a successful deposit. Idempotent and a no-op
    /// if the collection was not initialized or the passport feature is disabled.
    public(friend) fun ensure_passport(
        passport_account: address,
        user: address
    ) acquires PassportCollection, PassportRegistry {
        if (!exists<PassportCollection>(passport_account) || !exists<PassportRegistry>(passport_account)) {
            return
        };

        let enabled = borrow_global<PassportRegistry>(passport_account).enabled;
        if (!enabled) return;

        let already_minted = table::contains(
            &borrow_global<PassportRegistry>(passport_account).passports,
            user
        );
        if (already_minted) return;

        mint_passport(passport_account, user);
    }

    /// Admin kill switch. The lottery module performs the admin check.
    public(friend) fun set_enabled(passport_account: address, enabled: bool) acquires PassportRegistry {
        if (exists<PassportRegistry>(passport_account)) {
            borrow_global_mut<PassportRegistry>(passport_account).enabled = enabled;
        };
    }

    fun mint_passport(
        passport_account: address,
        user: address
    ) acquires PassportCollection, PassportRegistry {
        let collection = borrow_global<PassportCollection>(passport_account);
        let registry = borrow_global_mut<PassportRegistry>(passport_account);
        assert!(registry.enabled, error::invalid_state(E_NOT_INITIALIZED));
        assert!(!table::contains(&registry.passports, user), error::invalid_state(E_ALREADY_MINTED));

        let creator_signer = object::generate_signer_for_extending(&collection.creator_extend_ref);

        let name = string::utf8(b"HOGLET Lottery Ticket ");
        string::append(&mut name, string_utils::to_string(&user));

        let uri = string::utf8(METADATA_BASE_URI);
        string::append(&mut uri, string_utils::to_string(&user));

        let constructor_ref = token::create(
            &creator_signer,
            collection.collection_name,
            string::utf8(TOKEN_DESCRIPTION),
            name,
            option::none(),
            uri,
        );

        let obj_signer = object::generate_signer(&constructor_ref);
        let obj_addr = object::address_from_constructor_ref(&constructor_ref);
        move_to(&obj_signer, Passport {
            wallet: user,
            minted_at: timestamp::now_seconds(),
        });

        let token_obj = object::object_from_constructor_ref<Passport>(&constructor_ref);
        let transfer_ref = object::generate_transfer_ref(&constructor_ref);
        // Mint to the user first, then make it soulbound (the ref is dropped).
        object::transfer(&creator_signer, token_obj, user);
        object::disable_ungated_transfer(&transfer_ref);

        registry.minted = registry.minted + 1;
        table::add(&mut registry.passports, user, obj_addr);
        event::emit(PassportMinted { wallet: user, passport: obj_addr });
    }

    /// Token object address for `wallet`, or 0x0 when it has not minted yet.
    /// Used by the API so wallets can import the NFT by contract + token ID.
    #[view]
    public fun get_ticket_address(passport_account: address, wallet: address): address acquires PassportRegistry {
        if (!exists<PassportRegistry>(passport_account)) {
            return @0x0
        };
        let registry = borrow_global<PassportRegistry>(passport_account);
        if (table::contains(&registry.passports, wallet)) {
            *table::borrow(&registry.passports, wallet)
        } else {
            @0x0
        }
    }
}
