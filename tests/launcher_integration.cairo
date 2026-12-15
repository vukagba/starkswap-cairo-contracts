use core::serde::Serde;
use snforge_std::{
    ContractClassTrait, DeclareResultTrait, declare, start_cheat_caller_address,
    stop_cheat_caller_address,
};
use starknet::ContractAddress;
use starknet::class_hash::ClassHash;

#[starknet::interface]
trait ILaunchFactory<TContractState> {
    fn launch_token(
        ref self: TContractState,
        name: ByteArray,
        symbol: ByteArray,
        total_supply: u256,
        swap_fee_percent: u256,
        first_buy_strk: u256,
    ) -> (ContractAddress, ContractAddress);
    fn nominate_owner(ref self: TContractState, new_owner: ContractAddress);
    fn accept_ownership(ref self: TContractState);
    fn get_owner(self: @TContractState) -> ContractAddress;
    fn get_pending_owner(self: @TContractState) -> ContractAddress;
    fn set_launch_fee_strk(ref self: TContractState, new_fee: u256);
    fn get_config(self: @TContractState) -> (ContractAddress, ContractAddress, u256, u256);
    fn upgrade_factory(ref self: TContractState, new_class_hash: ClassHash);
    fn rollback_factory(ref self: TContractState);
    fn get_previous_class_hash(self: @TContractState) -> ClassHash;
}

#[starknet::interface]
trait ITestERC20<TContractState> {
    fn approve(ref self: TContractState, spender: ContractAddress, amount: u256) -> bool;
    fn balance_of(self: @TContractState, account: ContractAddress) -> u256;
}

#[starknet::interface]
trait IMockERC20<TContractState> {
    fn mint(ref self: TContractState, recipient: ContractAddress, amount: u256);
    fn approve(ref self: TContractState, spender: ContractAddress, amount: u256) -> bool;
    fn balance_of(self: @TContractState, account: ContractAddress) -> u256;
    fn configure_callback(ref self: TContractState, target: ContractAddress, amount: u256);
    fn configure_launch_callback(
        ref self: TContractState, target: ContractAddress, launch_fee: u256,
    );
    fn configure_sell_callback(ref self: TContractState, target: ContractAddress, tokens_in: u256);
}

#[starknet::interface]
trait IBondingCurveSale<TContractState> {
    fn buy(ref self: TContractState, gross_strk_in: u256, min_tokens_out: u256) -> u256;
    fn sell(ref self: TContractState, tokens_in: u256, min_strk_out: u256) -> u256;
    fn get_fees(self: @TContractState) -> (u256, u256);
    fn get_reserves(self: @TContractState) -> (u256, u256, u256);
    fn set_fees(ref self: TContractState, buy_fee_bps: u256, sell_fee_bps: u256);
}

#[starknet::contract]
mod MockERC20 {
    use core::serde::Serde;
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };
    use starknet::{ContractAddress, SyscallResultTrait, get_caller_address, syscalls};

    #[storage]
    struct Storage {
        balances: Map<ContractAddress, u256>,
        // This test mock uses one active owner per spender; production token
        // allowance behavior is covered by the real LaunchToken contract.
        allowances: Map<ContractAddress, u256>,
        callback_target: ContractAddress,
        callback_amount: u256,
        callback_enabled: bool,
        callback_launch: bool,
        callback_sell: bool,
    }

    #[abi(embed_v0)]
    impl MockERC20Impl of super::IMockERC20<ContractState> {
        fn mint(ref self: ContractState, recipient: ContractAddress, amount: u256) {
            self.balances.write(recipient, self.balances.read(recipient) + amount);
        }

        fn approve(ref self: ContractState, spender: ContractAddress, amount: u256) -> bool {
            self.allowances.write(spender, amount);
            true
        }

        fn balance_of(self: @ContractState, account: ContractAddress) -> u256 {
            self.balances.read(account)
        }

        fn configure_callback(ref self: ContractState, target: ContractAddress, amount: u256) {
            self.callback_target.write(target);
            self.callback_amount.write(amount);
            self.callback_launch.write(false);
            self.callback_sell.write(false);
            self.callback_enabled.write(true);
        }

        fn configure_launch_callback(
            ref self: ContractState, target: ContractAddress, launch_fee: u256,
        ) {
            self.callback_target.write(target);
            self.callback_amount.write(launch_fee);
            self.allowances.write(target, launch_fee);
            self.callback_launch.write(true);
            self.callback_sell.write(false);
            self.callback_enabled.write(true);
        }

        fn configure_sell_callback(
            ref self: ContractState, target: ContractAddress, tokens_in: u256,
        ) {
            self.callback_target.write(target);
            self.callback_amount.write(tokens_in);
            self.callback_launch.write(false);
            self.callback_sell.write(true);
            self.callback_enabled.write(true);
        }
    }

    #[external(v0)]
    fn transfer(ref self: ContractState, recipient: ContractAddress, amount: u256) -> bool {
        if self.callback_enabled.read() && self.callback_sell.read() {
            self.callback_enabled.write(false);
            let mut callback_data: Array<felt252> = array![];
            Serde::<u256>::serialize(@self.callback_amount.read(), ref callback_data);
            Serde::<u256>::serialize(@0_u256, ref callback_data);
            syscalls::call_contract_syscall(
                self.callback_target.read(), selector!("sell"), callback_data.span(),
            )
                .unwrap_syscall();
        }
        let sender = get_caller_address();
        let balance = self.balances.read(sender);
        assert(balance >= amount, 'BALANCE_LOW');
        self.balances.write(sender, balance - amount);
        self.balances.write(recipient, self.balances.read(recipient) + amount);
        true
    }

    #[external(v0)]
    fn transfer_from(
        ref self: ContractState, sender: ContractAddress, recipient: ContractAddress, amount: u256,
    ) -> bool {
        let spender = get_caller_address();

        // One-shot callback simulates a hostile token attempting to re-enter the sale.
        if self.callback_enabled.read() && !self.callback_sell.read() {
            self.callback_enabled.write(false);
            let mut callback_data: Array<felt252> = array![];
            if self.callback_launch.read() {
                let callback_name: ByteArray = "Nested launch";
                let callback_symbol: ByteArray = "NEST";
                Serde::<ByteArray>::serialize(@callback_name, ref callback_data);
                Serde::<ByteArray>::serialize(@callback_symbol, ref callback_data);
                Serde::<u256>::serialize(@1_000_000_000_000_000_000_u256, ref callback_data);
                Serde::<u256>::serialize(@1_u256, ref callback_data);
                Serde::<u256>::serialize(@0_u256, ref callback_data);
                syscalls::call_contract_syscall(
                    self.callback_target.read(), selector!("launch_token"), callback_data.span(),
                )
                    .unwrap_syscall();
            } else {
                Serde::<u256>::serialize(@self.callback_amount.read(), ref callback_data);
                Serde::<u256>::serialize(@0_u256, ref callback_data);
                syscalls::call_contract_syscall(
                    self.callback_target.read(), selector!("buy"), callback_data.span(),
                )
                    .unwrap_syscall();
            }
        }

        let allowance = self.allowances.read(spender);
        let balance = self.balances.read(sender);
        assert(allowance >= amount, 'ALLOWANCE_LOW');
        assert(balance >= amount, 'BALANCE_LOW');
        self.allowances.write(spender, allowance - amount);
        self.balances.write(sender, balance - amount);
        self.balances.write(recipient, self.balances.read(recipient) + amount);
        true
    }
}

fn deploy_mock_strk() -> ContractAddress {
    let class = declare("MockERC20").unwrap().contract_class();
    let (address, _) = class.deploy(@array![]).unwrap();
    address
}

fn deploy_factory(
    strk: ContractAddress, treasury: ContractAddress, launch_fee: u256, virtual_strk_reserve: u256,
) -> ContractAddress {
    let token_class_hash: ClassHash = *declare("LaunchToken").unwrap().contract_class().class_hash;
    let sale_class_hash: ClassHash = *declare("BondingCurveSale")
        .unwrap()
        .contract_class()
        .class_hash;
    let factory_class = declare("LaunchFactory").unwrap().contract_class();

    let mut calldata = array![];
    Serde::<ContractAddress>::serialize(@strk, ref calldata);
    Serde::<ContractAddress>::serialize(@treasury, ref calldata);
    Serde::<ClassHash>::serialize(@token_class_hash, ref calldata);
    Serde::<ClassHash>::serialize(@sale_class_hash, ref calldata);
    Serde::<u256>::serialize(@launch_fee, ref calldata);
    Serde::<u256>::serialize(@virtual_strk_reserve, ref calldata);

    let initial_owner: ContractAddress = 0x789.try_into().unwrap();
    Serde::<ContractAddress>::serialize(@initial_owner, ref calldata);

    let (factory_address, _) = factory_class.deploy(@calldata).unwrap();
    factory_address
}

fn launch_with_fee(
    fee_percent: u256,
) -> (ContractAddress, ContractAddress, ContractAddress, ContractAddress, ContractAddress) {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let user: ContractAddress = 0x456.try_into().unwrap();
    let launch_fee = 5_u256;
    let factory = deploy_factory(strk, treasury, launch_fee, 1_000_000_000_000_000_000_000_u256);

    let strk_token = IMockERC20Dispatcher { contract_address: strk };
    strk_token.mint(user, 1_000_000_000_000_000_000_000_u256);
    start_cheat_caller_address(strk, user);
    strk_token.approve(factory, launch_fee);
    stop_cheat_caller_address(strk);

    start_cheat_caller_address(factory, user);
    let (token_address, sale) = ILaunchFactoryDispatcher { contract_address: factory }
        .launch_token(
            "Integration Token", "ITK", 1_000_000_000_000_000_000_000_000_u256, fee_percent, 0,
        );
    stop_cheat_caller_address(factory);

    (strk, treasury, user, token_address, sale)
}

#[test]
#[should_panic]
fn factory_rejects_reentrant_launch_from_strk_token() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let user: ContractAddress = 0x456.try_into().unwrap();
    let launch_fee = 5_u256;
    let factory = deploy_factory(strk, treasury, launch_fee, 1_000_000_000_000_000_000_000_u256);
    let strk_token = IMockERC20Dispatcher { contract_address: strk };

    // Fund both the outer creator and the token contract. The token contract
    // also receives an allowance so a nested launch would get past fee payment
    // if the factory lock did not reject it first.
    strk_token.mint(user, launch_fee);
    strk_token.mint(strk, launch_fee);
    start_cheat_caller_address(strk, user);
    strk_token.approve(factory, launch_fee);
    stop_cheat_caller_address(strk);
    strk_token.configure_launch_callback(factory, launch_fee);

    start_cheat_caller_address(factory, user);
    ILaunchFactoryDispatcher { contract_address: factory }
        .launch_token("Outer launch", "OUT", 1_000_000_000_000_000_000_u256, 1, 0);
}

#[test]
fn factory_ownership_requires_new_owner_acceptance() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let factory = deploy_factory(strk, treasury, 5, 1_000_000_000_000_000_000_000_u256);
    let dispatcher = ILaunchFactoryDispatcher { contract_address: factory };
    let original_owner = dispatcher.get_owner();
    let new_owner: ContractAddress = 0x987.try_into().unwrap();

    start_cheat_caller_address(factory, original_owner);
    dispatcher.nominate_owner(new_owner);
    stop_cheat_caller_address(factory);

    assert(dispatcher.get_owner() == original_owner, 'OWNER_CHANGED_TOO_EARLY');
    assert(dispatcher.get_pending_owner() == new_owner, 'PENDING_OWNER_NOT_SET');

    start_cheat_caller_address(factory, new_owner);
    dispatcher.accept_ownership();
    stop_cheat_caller_address(factory);

    assert(dispatcher.get_owner() == new_owner, 'OWNERSHIP_NOT_ACCEPTED');
    assert(dispatcher.get_pending_owner() == 0.try_into().unwrap(), 'PENDING_OWNER_NOT_CLEARED');
}

#[test]
#[should_panic]
fn factory_rejects_ownership_acceptance_by_wrong_address() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let factory = deploy_factory(strk, treasury, 5, 1_000_000_000_000_000_000_000_u256);
    let dispatcher = ILaunchFactoryDispatcher { contract_address: factory };
    let original_owner = dispatcher.get_owner();
    let new_owner: ContractAddress = 0x789.try_into().unwrap();

    start_cheat_caller_address(factory, original_owner);
    dispatcher.nominate_owner(new_owner);
    stop_cheat_caller_address(factory);

    start_cheat_caller_address(factory, 0x456.try_into().unwrap());
    dispatcher.accept_ownership();
}

#[test]
#[should_panic]
fn factory_rejects_launch_fee_above_one_hundred_strk() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let factory = deploy_factory(strk, treasury, 5, 1_000_000_000_000_000_000_000_u256);
    let dispatcher = ILaunchFactoryDispatcher { contract_address: factory };
    let owner = dispatcher.get_owner();
    start_cheat_caller_address(factory, owner);
    dispatcher.set_launch_fee_strk(100_000_000_000_000_000_001_u256);
}

#[test]
fn factory_collects_launch_fee_and_deploys_token_and_sale() {
    let (strk, treasury, user, token, sale) = launch_with_fee(10);
    let strk_token = IMockERC20Dispatcher { contract_address: strk };
    let token_view = ITestERC20Dispatcher { contract_address: token };
    let sale_view = IBondingCurveSaleDispatcher { contract_address: sale };
    let (buy_fee, sell_fee) = sale_view.get_fees();

    assert(buy_fee == 1000 && sell_fee == 1000, 'TEN_PERCENT_FEE_NOT_SET');
    assert(strk_token.balance_of(treasury) == 5, 'LAUNCH_FEE_NOT_PAID');
    assert(token_view.balance_of(sale) == 1_000_000_000_000_000_000_000_000, 'SUPPLY_NOT_IN_SALE');
    assert(token_view.balance_of(user) == 0, 'USER_SHOULD_START_EMPTY');
}

#[test]
fn factory_accepts_one_percent_fee() {
    let (_, _, _, _, sale) = launch_with_fee(1);
    let sale_view = IBondingCurveSaleDispatcher { contract_address: sale };
    let (buy_fee, sell_fee) = sale_view.get_fees();
    assert(buy_fee == 100 && sell_fee == 100, 'ONE_PERCENT_FEE_NOT_SET');
}

#[test]
fn buy_and_sell_collect_ten_percent_fees() {
    let (strk, treasury, user, token, sale) = launch_with_fee(10);
    let strk_token = IMockERC20Dispatcher { contract_address: strk };
    let token_address = token;
    let token = ITestERC20Dispatcher { contract_address: token_address };
    let sale_dispatcher = IBondingCurveSaleDispatcher { contract_address: sale };

    start_cheat_caller_address(strk, user);
    strk_token.approve(sale, 100_000_000_000_000_000_000_u256);
    stop_cheat_caller_address(strk);
    start_cheat_caller_address(sale, user);
    let tokens_bought = sale_dispatcher.buy(100_000_000_000_000_000_000_u256, 1);

    let treasury_strk_after_buy = strk_token.balance_of(treasury);
    assert(treasury_strk_after_buy == 10_000_000_000_000_000_005_u256, 'BUY_FEE_NOT_PAID');
    assert(tokens_bought > 0, 'NO_TOKENS_BOUGHT');
    let (_, _, real_reserve_after_buy) = sale_dispatcher.get_reserves();
    assert(real_reserve_after_buy == 90_000_000_000_000_000_000_u256, 'BAD_REAL_RESERVE_AFTER_BUY');
    assert(strk_token.balance_of(sale) == real_reserve_after_buy, 'BAD_RESERVE_BUY');

    let tokens_to_sell = tokens_bought / 100;
    let sell_fee_tokens = tokens_to_sell / 10;
    let treasury_tokens_before_sell = token.balance_of(treasury);
    let sale_tokens_before_sell = token.balance_of(sale);
    start_cheat_caller_address(token_address, user);
    token.approve(sale, tokens_to_sell);
    stop_cheat_caller_address(token_address);
    start_cheat_caller_address(sale, user);
    let strk_received = sale_dispatcher.sell(tokens_to_sell, 1);
    stop_cheat_caller_address(sale);

    assert(strk_received > 0, 'NO_STRK_RECEIVED');
    assert(
        token.balance_of(treasury) == treasury_tokens_before_sell + sell_fee_tokens,
        'SELL_TOKEN_FEE_NOT_PAID',
    );
    assert(
        token.balance_of(sale) == sale_tokens_before_sell + tokens_to_sell - sell_fee_tokens,
        'CURVE_NET_TOKENS_BAD',
    );
    assert(strk_token.balance_of(treasury) == treasury_strk_after_buy, 'SELL_WRONG_FEE_CURRENCY');
    let (_, _, real_reserve_after_sell) = sale_dispatcher.get_reserves();
    assert(strk_token.balance_of(sale) == real_reserve_after_sell, 'BAD_RESERVE_SELL');
}

#[test]
#[should_panic]
fn factory_rejects_zero_percent_fee() {
    let _ = launch_with_fee(0);
}

#[test]
#[should_panic]
fn factory_rejects_eleven_percent_fee() {
    let _ = launch_with_fee(11);
}


#[test]
#[should_panic]
fn sale_rejects_fee_below_one_percent() {
    let (_, _, _, _, sale) = launch_with_fee(1);
    let sale_dispatcher = IBondingCurveSaleDispatcher { contract_address: sale };
    start_cheat_caller_address(sale, 0x456.try_into().unwrap());
    sale_dispatcher.set_fees(0, 100);
}

#[test]
#[should_panic]
fn sale_rejects_unauthorized_fee_change() {
    let (_, _, _, _, sale) = launch_with_fee(1);
    let sale_dispatcher = IBondingCurveSaleDispatcher { contract_address: sale };
    start_cheat_caller_address(sale, 0x789.try_into().unwrap());
    sale_dispatcher.set_fees(200, 200);
}

#[test]
#[should_panic]
fn buy_rejects_output_below_minimum() {
    let (_, _, user, _, sale) = launch_with_fee(1);
    let sale_dispatcher = IBondingCurveSaleDispatcher { contract_address: sale };
    start_cheat_caller_address(sale, user);
    sale_dispatcher.buy(100_000_000_000_000_000_000_u256, 1_000_000_000_000_000_000_000_000_u256);
}

#[test]
#[should_panic]
fn sell_rejects_when_real_strk_reserve_is_empty() {
    let (_, _, user, _, sale) = launch_with_fee(1);
    let sale_dispatcher = IBondingCurveSaleDispatcher { contract_address: sale };
    start_cheat_caller_address(sale, user);
    sale_dispatcher.sell(1_000_000_000_000_000_000_u256, 1);
}


#[test]
#[should_panic]
fn buy_rejects_reentrant_callback_from_strk_token() {
    let (strk, _, user, _, sale) = launch_with_fee(1);
    let strk_token = IMockERC20Dispatcher { contract_address: strk };
    let gross_input = 100_000_000_000_000_000_000_u256;

    // The mock token itself is funded so a successful nested buy would complete
    // if the sale's reentrancy lock were absent.
    strk_token.mint(strk, gross_input);
    start_cheat_caller_address(strk, user);
    strk_token.approve(sale, gross_input * 2);
    strk_token.configure_callback(sale, gross_input);
    stop_cheat_caller_address(strk);

    start_cheat_caller_address(sale, user);
    IBondingCurveSaleDispatcher { contract_address: sale }.buy(gross_input, 1);
}

#[test]
#[should_panic]
fn buy_rejects_missing_strk_allowance() {
    let (_, _, user, _, sale) = launch_with_fee(1);
    let sale_dispatcher = IBondingCurveSaleDispatcher { contract_address: sale };
    start_cheat_caller_address(sale, user);
    sale_dispatcher.buy(100_000_000_000_000_000_000_u256, 1);
}

#[test]
#[should_panic]
fn sell_rejects_missing_token_allowance() {
    let (strk, _, user, _, sale) = launch_with_fee(1);
    let strk_token = IMockERC20Dispatcher { contract_address: strk };
    let sale_dispatcher = IBondingCurveSaleDispatcher { contract_address: sale };
    start_cheat_caller_address(strk, user);
    strk_token.approve(sale, 100_000_000_000_000_000_000_u256);
    stop_cheat_caller_address(strk);
    start_cheat_caller_address(sale, user);
    let tokens_bought = sale_dispatcher.buy(100_000_000_000_000_000_000_u256, 1);
    assert(tokens_bought > 0, 'BUY_SETUP_FAILED');
    // Deliberately do not approve the sale to spend the user's tokens.
    sale_dispatcher.sell(tokens_bought / 100, 1);
}

#[test]
#[should_panic]
fn sale_owner_cannot_raise_fees_above_ten_percent() {
    let (_, _, user, _, sale) = launch_with_fee(1);
    let sale_dispatcher = IBondingCurveSaleDispatcher { contract_address: sale };
    start_cheat_caller_address(sale, user);
    sale_dispatcher.set_fees(1001, 100);
}


#[test]
#[should_panic]
fn factory_rejects_zero_launch_fee_at_deployment() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    deploy_factory(strk, treasury, 0, 1_000_000_000_000_000_000_000_u256);
}

#[test]
#[should_panic]
fn factory_rejects_launch_fee_above_cap_at_deployment() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    deploy_factory(
        strk, treasury, 100_000_000_000_000_000_001_u256, 1_000_000_000_000_000_000_000_u256,
    );
}

#[test]
#[should_panic]
fn factory_rejects_zero_virtual_strk_reserve() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    deploy_factory(strk, treasury, 5, 0);
}

#[test]
#[should_panic]
fn factory_rejects_zero_token_supply() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let user: ContractAddress = 0x456.try_into().unwrap();
    let fee = 5_u256;
    let factory = deploy_factory(strk, treasury, fee, 1_000_000_000_000_000_000_000_u256);
    let strk_token = IMockERC20Dispatcher { contract_address: strk };
    strk_token.mint(user, fee);
    start_cheat_caller_address(strk, user);
    strk_token.approve(factory, fee);
    stop_cheat_caller_address(strk);
    start_cheat_caller_address(factory, user);
    ILaunchFactoryDispatcher { contract_address: factory }.launch_token("Zero", "ZERO", 0, 1, 0);
}

#[test]
#[should_panic]
fn factory_rejects_unauthorized_launch_fee_change() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let factory = deploy_factory(strk, treasury, 5, 1_000_000_000_000_000_000_000_u256);
    let dispatcher = ILaunchFactoryDispatcher { contract_address: factory };
    start_cheat_caller_address(factory, 0x456.try_into().unwrap());
    dispatcher.set_launch_fee_strk(10);
}

#[test]
fn factory_owner_can_update_launch_fee_within_cap() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let factory = deploy_factory(strk, treasury, 5, 1_000_000_000_000_000_000_000_u256);
    let dispatcher = ILaunchFactoryDispatcher { contract_address: factory };
    let owner = dispatcher.get_owner();
    start_cheat_caller_address(factory, owner);
    dispatcher.set_launch_fee_strk(100_000_000_000_000_000_000_u256);
    stop_cheat_caller_address(factory);
    // The public config getter returns the current launch fee as its third value.
    let (_, _, fee, _) = dispatcher.get_config();
    assert(fee == 100_000_000_000_000_000_000_u256, 'VALID_FEE_UPDATE_FAILED');
}

#[test]
#[should_panic]
fn factory_rejects_nomination_by_non_owner() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let factory = deploy_factory(strk, treasury, 5, 1_000_000_000_000_000_000_000_u256);
    let dispatcher = ILaunchFactoryDispatcher { contract_address: factory };
    start_cheat_caller_address(factory, 0x456.try_into().unwrap());
    dispatcher.nominate_owner(0x987.try_into().unwrap());
}


#[test]
#[should_panic]
fn sell_rejects_reentrant_callback_from_strk_token() {
    let (strk, _, user, token_address, sale) = launch_with_fee(1);
    let strk_token = IMockERC20Dispatcher { contract_address: strk };
    let token = ITestERC20Dispatcher { contract_address: token_address };
    let sale_dispatcher = IBondingCurveSaleDispatcher { contract_address: sale };
    let gross_input = 100_000_000_000_000_000_000_u256;

    start_cheat_caller_address(strk, user);
    strk_token.approve(sale, gross_input);
    stop_cheat_caller_address(strk);
    start_cheat_caller_address(sale, user);
    let tokens_bought = sale_dispatcher.buy(gross_input, 1);
    stop_cheat_caller_address(sale);

    let tokens_to_sell = tokens_bought / 100;
    start_cheat_caller_address(token_address, user);
    token.approve(sale, tokens_to_sell);
    stop_cheat_caller_address(token_address);

    // The malicious STRK token attempts a nested sell during the outer sell's
    // STRK fee payout. The sale lock must reject it.
    strk_token.configure_sell_callback(sale, tokens_to_sell);
    start_cheat_caller_address(sale, user);
    sale_dispatcher.sell(tokens_to_sell, 1);
}


#[test]
fn sale_owner_can_set_maximum_ten_percent_fees() {
    let (_, _, user, _, sale) = launch_with_fee(1);
    let sale_dispatcher = IBondingCurveSaleDispatcher { contract_address: sale };
    start_cheat_caller_address(sale, user);
    sale_dispatcher.set_fees(1000, 1000);
    stop_cheat_caller_address(sale);
    let (buy_fee, sell_fee) = sale_dispatcher.get_fees();
    assert(buy_fee == 1000 && sell_fee == 1000, 'MAX_FEES_NOT_ACCEPTED');
}

#[test]
fn creator_can_optionally_buy_during_launch() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let user: ContractAddress = 0x456.try_into().unwrap();
    let launch_fee = 5_u256;
    let first_buy = 10_000_u256;
    let buy_fee = 100_u256;
    let factory = deploy_factory(strk, treasury, launch_fee, 1_000_000_000_000_000_000_000_u256);
    let strk_token = IMockERC20Dispatcher { contract_address: strk };
    strk_token.mint(user, 1_000_000_u256);

    start_cheat_caller_address(strk, user);
    strk_token.approve(factory, launch_fee + first_buy);
    stop_cheat_caller_address(strk);

    start_cheat_caller_address(factory, user);
    let (token_address, sale) = ILaunchFactoryDispatcher { contract_address: factory }
        .launch_token("First Buy Token", "FBT", 1_000_000_000_000_000_000_u256, 1, first_buy);
    stop_cheat_caller_address(factory);

    let token = ITestERC20Dispatcher { contract_address: token_address };
    let sale_view = IBondingCurveSaleDispatcher { contract_address: sale };

    assert(token.balance_of(user) > 0, 'CREATOR_FIRST_BUY_NO_TOKENS');
    assert(strk_token.balance_of(treasury) == launch_fee + buy_fee, 'FIRST_BUY_FEES_WRONG');

    let (_, _, real_strk_reserve) = sale_view.get_reserves();
    assert(real_strk_reserve == first_buy - buy_fee, 'FIRST_BUY_RESERVE_WRONG');
}

#[test]
fn factory_owner_can_upgrade_implementation_without_changing_config() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let launch_fee = 50_000_000_000_000_000_000_u256;
    let virtual_reserve = 70_000_000_000_000_000_000_000_u256;
    let factory = deploy_factory(strk, treasury, launch_fee, virtual_reserve);
    let dispatcher = ILaunchFactoryDispatcher { contract_address: factory };
    let owner = dispatcher.get_owner();
    let replacement_class_hash: ClassHash =
        *declare("LaunchFactory").unwrap().contract_class().class_hash;

    start_cheat_caller_address(factory, owner);
    dispatcher.upgrade_factory(replacement_class_hash);
    stop_cheat_caller_address(factory);

    let (stored_strk, stored_treasury, stored_fee, stored_virtual_reserve) =
        dispatcher.get_config();
    assert(stored_strk == strk, 'UPGRADE_CHANGED_STRK');
    assert(stored_treasury == treasury, 'UPGRADE_CHANGED_TREASURY');
    assert(stored_fee == launch_fee, 'UPGRADE_CHANGED_LAUNCH_FEE');
    assert(stored_virtual_reserve == virtual_reserve, 'UPGRADE_CHANGED_VIRTUAL_RESERVE');
}

#[test]
#[should_panic]
fn factory_rejects_unauthorized_implementation_upgrade() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let factory = deploy_factory(strk, treasury, 5, 70_000_000_000_000_000_000_000_u256);
    let replacement_class_hash: ClassHash =
        *declare("LaunchFactory").unwrap().contract_class().class_hash;
    start_cheat_caller_address(factory, 0x456.try_into().unwrap());
    ILaunchFactoryDispatcher { contract_address: factory }.upgrade_factory(replacement_class_hash);
}

#[test]
#[should_panic]
fn factory_rejects_zero_implementation_class_hash() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let factory = deploy_factory(strk, treasury, 5, 70_000_000_000_000_000_000_000_u256);
    let owner = ILaunchFactoryDispatcher { contract_address: factory }.get_owner();
    start_cheat_caller_address(factory, owner);
    ILaunchFactoryDispatcher { contract_address: factory }.upgrade_factory(0.try_into().unwrap());
}


#[test]
fn factory_owner_can_rollback_to_previous_implementation_without_changing_config() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let launch_fee = 50_000_000_000_000_000_000_u256;
    let virtual_reserve = 70_000_000_000_000_000_000_000_u256;
    let factory = deploy_factory(strk, treasury, launch_fee, virtual_reserve);
    let dispatcher = ILaunchFactoryDispatcher { contract_address: factory };
    let owner = dispatcher.get_owner();
    let original_class_hash: ClassHash = *declare("LaunchFactory").unwrap().contract_class().class_hash;

    start_cheat_caller_address(factory, owner);
    dispatcher.upgrade_factory(original_class_hash);
    assert(dispatcher.get_previous_class_hash() == original_class_hash, 'ROLLBACK_HASH_NOT_STORED');
    dispatcher.rollback_factory();
    stop_cheat_caller_address(factory);

    assert(dispatcher.get_previous_class_hash() == 0.try_into().unwrap(), 'ROLLBACK_SLOT_NOT_CLEARED');
    let (stored_strk, stored_treasury, stored_fee, stored_virtual_reserve) = dispatcher.get_config();
    assert(stored_strk == strk, 'ROLLBACK_CHANGED_STRK');
    assert(stored_treasury == treasury, 'ROLLBACK_CHANGED_TREASURY');
    assert(stored_fee == launch_fee, 'ROLLBACK_CHANGED_LAUNCH_FEE');
    assert(stored_virtual_reserve == virtual_reserve, 'ROLLBACK_CHANGED_RESERVE');
}

#[test]
#[should_panic]
fn factory_rejects_unauthorized_rollback() {
    let strk = deploy_mock_strk();
    let treasury: ContractAddress = 0x123.try_into().unwrap();
    let factory = deploy_factory(strk, treasury, 5, 70_000_000_000_000_000_000_000_u256);
    let dispatcher = ILaunchFactoryDispatcher { contract_address: factory };
    let owner = dispatcher.get_owner();
    let class_hash: ClassHash = *declare("LaunchFactory").unwrap().contract_class().class_hash;
    start_cheat_caller_address(factory, owner);
    dispatcher.upgrade_factory(class_hash);
    start_cheat_caller_address(factory, 0x456.try_into().unwrap());
    dispatcher.rollback_factory();
}
