#[starknet::interface]
pub trait IERC20<TContractState> {
    fn transfer(
        ref self: TContractState, recipient: starknet::ContractAddress, amount: u256,
    ) -> bool;
    fn transfer_from(
        ref self: TContractState,
        sender: starknet::ContractAddress,
        recipient: starknet::ContractAddress,
        amount: u256,
    ) -> bool;
}

#[starknet::contract]
pub mod BondingCurveSale {
    use core::num::traits::Zero;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::{ContractAddress, get_caller_address, get_contract_address};
    use crate::curve_math::{buy_quote, fee_amount, sell_quote};
    use super::{IERC20Dispatcher, IERC20DispatcherTrait};

    const MAX_FEE_BPS: u256 = 1000;
    const MAX_RESERVE: u256 = 100000000000000000000000000000000000000;

    #[storage]
    struct Storage {
        token: ContractAddress,
        strk: ContractAddress,
        treasury: ContractAddress,
        owner: ContractAddress,
        factory: ContractAddress,
        virtual_token_reserve: u256,
        virtual_strk_reserve: u256,
        real_strk_reserve: u256,
        buy_fee_bps: u256,
        sell_fee_bps: u256,
        entered: bool,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        Bought: Bought,
        SoldWithTokenFee: SoldWithTokenFee,
        FeesUpdated: FeesUpdated,
    }

    #[derive(Drop, starknet::Event)]
    struct Bought {
        #[key]
        buyer: ContractAddress,
        gross_strk_in: u256,
        fee_strk: u256,
        tokens_out: u256,
    }

    #[derive(Drop, starknet::Event)]
    struct SoldWithTokenFee {
        #[key]
        seller: ContractAddress,
        tokens_in: u256,
        fee_tokens: u256,
        net_tokens_in: u256,
        strk_out: u256,
    }

    #[derive(Drop, starknet::Event)]
    struct FeesUpdated {
        buy_fee_bps: u256,
        sell_fee_bps: u256,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        token: ContractAddress,
        strk: ContractAddress,
        treasury: ContractAddress,
        factory: ContractAddress,
        virtual_token_reserve: u256,
        virtual_strk_reserve: u256,
        buy_fee_bps: u256,
        sell_fee_bps: u256,
        sale_owner: ContractAddress,
    ) {
        assert(!token.is_zero(), 'BAD_TOKEN');
        assert(!strk.is_zero(), 'BAD_STRK');
        assert(!treasury.is_zero(), 'BAD_TREASURY');
        assert(!factory.is_zero(), 'BAD_FACTORY');
        assert(!sale_owner.is_zero(), 'BAD_OWNER');
        assert(virtual_token_reserve > 0, 'ZERO_TOKEN_RESERVE');
        assert(virtual_strk_reserve > 0, 'ZERO_STRK_RESERVE');
        assert(virtual_token_reserve <= MAX_RESERVE, 'TOKEN_RESERVE_TOO_HIGH');
        assert(virtual_strk_reserve <= MAX_RESERVE, 'STRK_RESERVE_TOO_HIGH');
        assert(buy_fee_bps >= 100 && buy_fee_bps <= MAX_FEE_BPS, 'BAD_BUY_FEE');
        assert(sell_fee_bps >= 100 && sell_fee_bps <= MAX_FEE_BPS, 'BAD_SELL_FEE');

        self.token.write(token);
        self.strk.write(strk);
        self.treasury.write(treasury);
        self.factory.write(factory);
        self.owner.write(sale_owner);
        self.virtual_token_reserve.write(virtual_token_reserve);
        self.virtual_strk_reserve.write(virtual_strk_reserve);
        self.real_strk_reserve.write(0);
        self.buy_fee_bps.write(buy_fee_bps);
        self.sell_fee_bps.write(sell_fee_bps);
        self.entered.write(false);
    }

    #[external(v0)]
    fn buy(ref self: ContractState, gross_strk_in: u256, min_tokens_out: u256) -> u256 {
        let caller = get_caller_address();
        assert(!caller.is_zero(), 'BAD_CALLER');
        assert(gross_strk_in > 0, 'ZERO_INPUT');
        assert(!self.entered.read(), 'REENTRANT');

        let fee = fee_amount(gross_strk_in, self.buy_fee_bps.read());
        let net_in = gross_strk_in - fee;
        assert(net_in > 0, 'INPUT_TOO_SMALL');

        let (new_x, new_y, tokens_out) = buy_quote(
            self.virtual_strk_reserve.read(), self.virtual_token_reserve.read(), net_in,
        );
        assert(tokens_out >= min_tokens_out, 'SLIPPAGE');
        assert(tokens_out > 0, 'ZERO_OUTPUT');
        assert(net_in <= MAX_RESERVE - self.real_strk_reserve.read(), 'REAL_RESERVE_TOO_HIGH');

        self.entered.write(true);
        let strk = IERC20Dispatcher { contract_address: self.strk.read() };
        let sale_address = get_contract_address();
        assert(strk.transfer_from(caller, sale_address, net_in), 'STRK_TRANSFER_FAILED');
        if fee > 0 {
            assert(strk.transfer_from(caller, self.treasury.read(), fee), 'FEE_TRANSFER_FAILED');
        }

        let token = IERC20Dispatcher { contract_address: self.token.read() };
        assert(token.transfer(caller, tokens_out), 'TOKEN_TRANSFER_FAILED');

        self.virtual_strk_reserve.write(new_x);
        self.virtual_token_reserve.write(new_y);
        self.real_strk_reserve.write(self.real_strk_reserve.read() + net_in);
        self.entered.write(false);

        self
            .emit(
                Event::Bought(Bought { buyer: caller, gross_strk_in, fee_strk: fee, tokens_out }),
            );
        tokens_out
    }

    // Factory-only purchase using STRK already transferred into this sale.
    // The creator is the buyer; no second transfer_from or approval is needed.
    #[external(v0)]
    fn buy_for_prepaid(
        ref self: ContractState, buyer: ContractAddress, gross_strk_in: u256, min_tokens_out: u256,
    ) -> u256 {
        assert(get_caller_address() == self.factory.read(), 'NOT_FACTORY');
        assert(!buyer.is_zero(), 'BAD_BUYER');
        assert(gross_strk_in > 0, 'ZERO_INPUT');
        assert(!self.entered.read(), 'REENTRANT');

        let fee = fee_amount(gross_strk_in, self.buy_fee_bps.read());
        let net_in = gross_strk_in - fee;
        assert(net_in > 0, 'INPUT_TOO_SMALL');

        let (new_x, new_y, tokens_out) = buy_quote(
            self.virtual_strk_reserve.read(), self.virtual_token_reserve.read(), net_in,
        );
        assert(tokens_out >= min_tokens_out, 'SLIPPAGE');
        assert(tokens_out > 0, 'ZERO_OUTPUT');
        assert(net_in <= MAX_RESERVE - self.real_strk_reserve.read(), 'REAL_RESERVE_TOO_HIGH');

        self.entered.write(true);

        let strk = IERC20Dispatcher { contract_address: self.strk.read() };
        if fee > 0 {
            assert(strk.transfer(self.treasury.read(), fee), 'FEE_TRANSFER_FAILED');
        }

        let token = IERC20Dispatcher { contract_address: self.token.read() };
        assert(token.transfer(buyer, tokens_out), 'TOKEN_TRANSFER_FAILED');

        self.virtual_strk_reserve.write(new_x);
        self.virtual_token_reserve.write(new_y);
        self.real_strk_reserve.write(self.real_strk_reserve.read() + net_in);
        self.entered.write(false);

        self.emit(Event::Bought(Bought { buyer, gross_strk_in, fee_strk: fee, tokens_out }));

        tokens_out
    }

    #[external(v0)]
    fn sell(ref self: ContractState, tokens_in: u256, min_strk_out: u256) -> u256 {
        let caller = get_caller_address();
        assert(!caller.is_zero(), 'BAD_CALLER');
        assert(tokens_in > 0, 'ZERO_INPUT');
        assert(!self.entered.read(), 'REENTRANT');

        // Sell fees are denominated in the token being sold. Only the net
        // token amount enters the curve; the treasury receives the token fee.
        let fee_tokens = fee_amount(tokens_in, self.sell_fee_bps.read());
        let net_tokens_in = tokens_in - fee_tokens;
        assert(net_tokens_in > 0, 'INPUT_TOO_SMALL');

        let (new_x, new_y, strk_out) = sell_quote(
            self.virtual_strk_reserve.read(), self.virtual_token_reserve.read(), net_tokens_in,
        );
        assert(strk_out <= self.real_strk_reserve.read(), 'RESERVE_LOW');
        assert(strk_out >= min_strk_out, 'SLIPPAGE');
        assert(strk_out > 0, 'ZERO_OUTPUT');

        self.entered.write(true);
        let token = IERC20Dispatcher { contract_address: self.token.read() };
        // Pull the full amount into the sale, then forward the fee. This keeps
        // the transfer atomic and leaves only net_tokens_in in curve inventory.
        assert(
            token.transfer_from(caller, get_contract_address(), tokens_in), 'TOKEN_TRANSFER_FAILED',
        );
        if fee_tokens > 0 {
            assert(token.transfer(self.treasury.read(), fee_tokens), 'FEE_TRANSFER_FAILED');
        }

        let strk = IERC20Dispatcher { contract_address: self.strk.read() };
        assert(strk.transfer(caller, strk_out), 'STRK_TRANSFER_FAILED');

        self.virtual_token_reserve.write(new_y);
        self.virtual_strk_reserve.write(new_x);
        self.real_strk_reserve.write(self.real_strk_reserve.read() - strk_out);
        self.entered.write(false);

        self.emit(
            Event::SoldWithTokenFee(
                SoldWithTokenFee { seller: caller, tokens_in, fee_tokens, net_tokens_in, strk_out },
            ),
        );
        strk_out
    }

    #[external(v0)]
    fn set_fees(ref self: ContractState, buy_fee_bps: u256, sell_fee_bps: u256) {
        assert(get_caller_address() == self.owner.read(), 'NOT_OWNER');
        assert(buy_fee_bps >= 100 && buy_fee_bps <= MAX_FEE_BPS, 'BAD_BUY_FEE');
        assert(sell_fee_bps >= 100 && sell_fee_bps <= MAX_FEE_BPS, 'BAD_SELL_FEE');
        self.buy_fee_bps.write(buy_fee_bps);
        self.sell_fee_bps.write(sell_fee_bps);
        self.emit(Event::FeesUpdated(FeesUpdated { buy_fee_bps, sell_fee_bps }));
    }

    #[external(v0)]
    fn get_reserves(self: @ContractState) -> (u256, u256, u256) {
        (
            self.virtual_token_reserve.read(),
            self.virtual_strk_reserve.read(),
            self.real_strk_reserve.read(),
        )
    }

    #[external(v0)]
    fn get_fees(self: @ContractState) -> (u256, u256) {
        (self.buy_fee_bps.read(), self.sell_fee_bps.read())
    }
}
