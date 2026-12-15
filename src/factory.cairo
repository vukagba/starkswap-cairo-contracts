use starknet::ContractAddress;

#[starknet::interface]
pub trait IFactoryERC20<TContractState> {
    fn transfer(ref self: TContractState, recipient: ContractAddress, amount: u256) -> bool;

    fn transfer_from(
        ref self: TContractState, sender: ContractAddress, recipient: ContractAddress, amount: u256,
    ) -> bool;
}

#[starknet::interface]
pub trait IFactorySale<TContractState> {
    fn buy_for_prepaid(
        ref self: TContractState, buyer: ContractAddress, gross_strk_in: u256, min_tokens_out: u256,
    ) -> u256;
}

const MAX_RESERVE: u256 = 100000000000000000000000000000000000000;
const MAX_LAUNCH_FEE_STRK: u256 = 100000000000000000000;

#[starknet::contract]
pub mod LaunchFactory {
    use core::num::traits::Zero;
    use core::serde::Serde;
    use starknet::class_hash::ClassHash;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::syscalls::{deploy_syscall, get_class_hash_at_syscall, replace_class_syscall};
    use starknet::{ContractAddress, SyscallResultTrait, get_caller_address, get_contract_address};
    use crate::curve_math::{buy_quote, fee_amount};
    use super::{
        IFactoryERC20Dispatcher, IFactoryERC20DispatcherTrait, IFactorySaleDispatcher,
        IFactorySaleDispatcherTrait, MAX_LAUNCH_FEE_STRK, MAX_RESERVE,
    };

    #[storage]
    struct Storage {
        owner: ContractAddress,
        pending_owner: ContractAddress,
        strk: ContractAddress,
        treasury: ContractAddress,
        token_class_hash: ClassHash,
        sale_class_hash: ClassHash,
        launch_fee_strk: u256,
        virtual_strk_reserve: u256,
        next_launch_id: felt252,
        entered: bool,
        // Appended upgrade metadata: preserve all earlier storage slots.
        previous_class_hash: ClassHash,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        TokenLaunched: TokenLaunched,
        LaunchFeeUpdated: LaunchFeeUpdated,
        OwnershipTransferStarted: OwnershipTransferStarted,
        OwnershipTransferred: OwnershipTransferred,
        FactoryUpgraded: FactoryUpgraded,
        FactoryRolledBack: FactoryRolledBack,
    }

    #[derive(Drop, starknet::Event)]
    struct TokenLaunched {
        #[key]
        launch_id: felt252,
        #[key]
        creator: ContractAddress,
        token: ContractAddress,
        sale: ContractAddress,
        total_supply: u256,
        launch_fee_strk: u256,
    }

    #[derive(Drop, starknet::Event)]
    struct LaunchFeeUpdated {
        launch_fee_strk: u256,
    }

    #[derive(Drop, starknet::Event)]
    struct OwnershipTransferStarted {
        #[key]
        current_owner: ContractAddress,
        #[key]
        pending_owner: ContractAddress,
    }

    #[derive(Drop, starknet::Event)]
    struct FactoryUpgraded {
        previous_class_hash: ClassHash,
        new_class_hash: ClassHash,
    }

    #[derive(Drop, starknet::Event)]
    struct FactoryRolledBack {
        failed_class_hash: ClassHash,
        restored_class_hash: ClassHash,
    }

    #[derive(Drop, starknet::Event)]
    struct OwnershipTransferred {
        #[key]
        previous_owner: ContractAddress,
        #[key]
        new_owner: ContractAddress,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        strk: ContractAddress,
        treasury: ContractAddress,
        token_class_hash: ClassHash,
        sale_class_hash: ClassHash,
        launch_fee_strk: u256,
        virtual_strk_reserve: u256,
        initial_owner: ContractAddress,
    ) {
        assert(!strk.is_zero(), 'BAD_STRK');
        assert(!treasury.is_zero(), 'BAD_TREASURY');
        assert(!token_class_hash.is_zero(), 'BAD_TOKEN_CLASS');
        assert(!sale_class_hash.is_zero(), 'BAD_SALE_CLASS');
        assert(!initial_owner.is_zero(), 'BAD_INITIAL_OWNER');
        assert(launch_fee_strk > 0, 'ZERO_LAUNCH_FEE');
        assert(launch_fee_strk <= MAX_LAUNCH_FEE_STRK, 'LAUNCH_FEE_TOO_HIGH');
        assert(virtual_strk_reserve > 0, 'ZERO_VIRTUAL_STRK');
        assert(virtual_strk_reserve <= MAX_RESERVE, 'VIRTUAL_STRK_TOO_HIGH');

        self.owner.write(initial_owner);
        self.pending_owner.write(0.try_into().unwrap());
        self.strk.write(strk);
        self.treasury.write(treasury);
        self.token_class_hash.write(token_class_hash);
        self.sale_class_hash.write(sale_class_hash);
        self.launch_fee_strk.write(launch_fee_strk);
        self.virtual_strk_reserve.write(virtual_strk_reserve);
        self.next_launch_id.write(1);
        self.entered.write(false);
        self.previous_class_hash.write(0.try_into().unwrap());
    }

    #[external(v0)]
    fn launch_token(
        ref self: ContractState,
        name: ByteArray,
        symbol: ByteArray,
        total_supply: u256,
        swap_fee_percent: u256,
        first_buy_strk: u256,
    ) -> (ContractAddress, ContractAddress) {
        let creator = get_caller_address();

        assert(!creator.is_zero(), 'BAD_CREATOR');
        assert(!self.entered.read(), 'REENTRANT');
        assert(total_supply > 0, 'ZERO_SUPPLY');
        assert(total_supply <= MAX_RESERVE, 'SUPPLY_TOO_HIGH');
        assert(swap_fee_percent >= 1 && swap_fee_percent <= 10, 'BAD_SWAP_FEE');

        // This is an absolute safety bound, not a percentage-of-supply cap.
        assert(first_buy_strk <= MAX_RESERVE, 'FIRST_BUY_TOO_HIGH');

        let launch_fee = self.launch_fee_strk.read();
        let total_due = launch_fee + first_buy_strk;
        let factory_address = get_contract_address();

        self.entered.write(true);

        let strk = IFactoryERC20Dispatcher { contract_address: self.strk.read() };

        // Collect both amounts once. The wallet approves total_due.
        assert(strk.transfer_from(creator, factory_address, total_due), 'STRK_COLLECTION_FAILED');

        // The existing launch fee is paid exactly once.
        assert(strk.transfer(self.treasury.read(), launch_fee), 'LAUNCH_FEE_FAILED');

        let launch_id = self.next_launch_id.read();
        self.next_launch_id.write(launch_id + 1);

        let mut token_calldata = array![];
        Serde::<ByteArray>::serialize(@name, ref token_calldata);
        Serde::<ByteArray>::serialize(@symbol, ref token_calldata);
        Serde::<u256>::serialize(@total_supply, ref token_calldata);
        Serde::<ContractAddress>::serialize(@factory_address, ref token_calldata);

        let (token_address, _) = deploy_syscall(
            self.token_class_hash.read(), launch_id, token_calldata.span(), false,
        )
            .unwrap_syscall();

        let strk_address = self.strk.read();
        let treasury_address = self.treasury.read();
        let curve_strk_reserve = self.virtual_strk_reserve.read();
        let swap_fee_bps = swap_fee_percent * 100;

        let mut sale_calldata = array![];
        Serde::<ContractAddress>::serialize(@token_address, ref sale_calldata);
        Serde::<ContractAddress>::serialize(@strk_address, ref sale_calldata);
        Serde::<ContractAddress>::serialize(@treasury_address, ref sale_calldata);

        // Must match the updated BondingCurveSale constructor.
        Serde::<ContractAddress>::serialize(@factory_address, ref sale_calldata);
        Serde::<u256>::serialize(@total_supply, ref sale_calldata);
        Serde::<u256>::serialize(@curve_strk_reserve, ref sale_calldata);
        Serde::<u256>::serialize(@swap_fee_bps, ref sale_calldata);
        Serde::<u256>::serialize(@swap_fee_bps, ref sale_calldata);
        Serde::<ContractAddress>::serialize(@creator, ref sale_calldata);

        let (sale_address, _) = deploy_syscall(
            self.sale_class_hash.read(), launch_id, sale_calldata.span(), false,
        )
            .unwrap_syscall();

        let token = IFactoryERC20Dispatcher { contract_address: token_address };

        assert(token.transfer(sale_address, total_supply), 'INVENTORY_TRANSFER_FAILED');

        // The sale receives the creator's gross STRK amount and executes
        // the same fee and curve calculations as an ordinary buy.
        if first_buy_strk > 0 {
            assert(strk.transfer(sale_address, first_buy_strk), 'FIRST_BUY_TRANSFER_FAILED');

            let sale = IFactorySaleDispatcher { contract_address: sale_address };

            // Enforce the exact initial-curve quote for this atomic launch.
            let first_buy_fee = fee_amount(first_buy_strk, swap_fee_bps);
            let first_buy_net = first_buy_strk - first_buy_fee;
            let (_, _, minimum_tokens_out) = buy_quote(
                curve_strk_reserve, total_supply, first_buy_net,
            );

            sale.buy_for_prepaid(creator, first_buy_strk, minimum_tokens_out);
        }

        self.entered.write(false);

        self
            .emit(
                Event::TokenLaunched(
                    TokenLaunched {
                        launch_id,
                        creator,
                        token: token_address,
                        sale: sale_address,
                        total_supply,
                        launch_fee_strk: launch_fee,
                    },
                ),
            );

        (token_address, sale_address)
    }

    #[external(v0)]
    fn set_launch_fee_strk(ref self: ContractState, new_fee: u256) {
        assert(get_caller_address() == self.owner.read(), 'NOT_OWNER');
        assert(new_fee > 0, 'ZERO_LAUNCH_FEE');
        assert(new_fee <= MAX_LAUNCH_FEE_STRK, 'LAUNCH_FEE_TOO_HIGH');

        self.launch_fee_strk.write(new_fee);
        self.emit(Event::LaunchFeeUpdated(LaunchFeeUpdated { launch_fee_strk: new_fee }));
    }

    #[external(v0)]
    fn nominate_owner(ref self: ContractState, new_owner: ContractAddress) {
        let current_owner = self.owner.read();
        assert(get_caller_address() == current_owner, 'NOT_OWNER');
        assert(!new_owner.is_zero(), 'BAD_NEW_OWNER');
        assert(new_owner != current_owner, 'SAME_OWNER');

        self.pending_owner.write(new_owner);
        self
            .emit(
                Event::OwnershipTransferStarted(
                    OwnershipTransferStarted { current_owner, pending_owner: new_owner },
                ),
            );
    }

    #[external(v0)]
    fn accept_ownership(ref self: ContractState) {
        let caller = get_caller_address();
        assert(caller == self.pending_owner.read(), 'NOT_PENDING_OWNER');

        let previous_owner = self.owner.read();
        self.owner.write(caller);
        self.pending_owner.write(0.try_into().unwrap());

        self
            .emit(
                Event::OwnershipTransferred(
                    OwnershipTransferred { previous_owner, new_owner: caller },
                ),
            );
    }

    // Owner-authorized implementation upgrade. This replaces only the
    // Factory's code; it does not modify this contract's storage or any
    // already-deployed Sale contract and its fee settings.
    #[external(v0)]
    fn upgrade_factory(ref self: ContractState, new_class_hash: ClassHash) {
        assert(get_caller_address() == self.owner.read(), 'NOT_OWNER');
        assert(!new_class_hash.is_zero(), 'BAD_CLASS_HASH');

        let previous_class_hash = get_class_hash_at_syscall(get_contract_address()).unwrap_syscall();
        self.previous_class_hash.write(previous_class_hash);
        replace_class_syscall(new_class_hash).unwrap_syscall();
        self.emit(Event::FactoryUpgraded(FactoryUpgraded { previous_class_hash, new_class_hash }));
    }

    // One-step rollback to the immediately preceding implementation.
    // The rollback slot is cleared so a failed implementation cannot be
    // repeatedly reselected by accident; a fresh reviewed upgrade is needed.
    #[external(v0)]
    fn rollback_factory(ref self: ContractState) {
        assert(get_caller_address() == self.owner.read(), 'NOT_OWNER');
        let restored_class_hash = self.previous_class_hash.read();
        assert(!restored_class_hash.is_zero(), 'NO_ROLLBACK_CLASS');
        let failed_class_hash = get_class_hash_at_syscall(get_contract_address()).unwrap_syscall();
        self.previous_class_hash.write(0.try_into().unwrap());
        replace_class_syscall(restored_class_hash).unwrap_syscall();
        self.emit(Event::FactoryRolledBack(FactoryRolledBack { failed_class_hash, restored_class_hash }));
    }

    #[external(v0)]
    fn get_previous_class_hash(self: @ContractState) -> ClassHash {
        self.previous_class_hash.read()
    }

    #[external(v0)]
    fn get_owner(self: @ContractState) -> ContractAddress {
        self.owner.read()
    }

    #[external(v0)]
    fn get_pending_owner(self: @ContractState) -> ContractAddress {
        self.pending_owner.read()
    }

    #[external(v0)]
    fn get_config(self: @ContractState) -> (ContractAddress, ContractAddress, u256, u256) {
        (
            self.strk.read(),
            self.treasury.read(),
            self.launch_fee_strk.read(),
            self.virtual_strk_reserve.read(),
        )
    }
}
