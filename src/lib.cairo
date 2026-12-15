#[starknet::contract]
pub mod LaunchToken {
    use core::num::traits::Zero;
    use openzeppelin_token::erc20::{DefaultConfig, ERC20Component, ERC20HooksEmptyImpl};
    use starknet::ContractAddress;

    component!(path: ERC20Component, storage: erc20, event: ERC20Event);

    #[abi(embed_v0)]
    impl ERC20MixinImpl = ERC20Component::ERC20MixinImpl<ContractState>;
    impl ERC20InternalImpl = ERC20Component::InternalImpl<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        erc20: ERC20Component::Storage,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        ERC20Event: ERC20Component::Event,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState,
        name: ByteArray,
        symbol: ByteArray,
        initial_supply: u256,
        initial_recipient: ContractAddress,
    ) {
        assert(!initial_recipient.is_zero(), 'INVALID_RECIPIENT');
        assert(initial_supply > 0, 'ZERO_SUPPLY');

        self.erc20.initializer(name, symbol);
        self.erc20.mint(initial_recipient, initial_supply);
    }
}

pub mod curve_math;
pub mod factory;
pub mod sale;
