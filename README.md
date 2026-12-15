# StarkSwap Cairo Contracts

Public source repository for the Cairo smart contracts powering the StarkSwap Starknet token launchpad.

## What's included

- **LaunchToken** — fixed-supply ERC-20 token implementation using OpenZeppelin Contracts for Cairo.
- **LaunchFactory** — deploys token and bonding-curve sale instances, collects the configured STRK launch fee, and emits launch events.
- **BondingCurveSale** — buy and sell settlement against virtual reserves, with tracked real STRK reserves, slippage checks, and configurable fees.
- **Curve math** — integer-only constant-product quote and fee calculations.
- **Tests** — Cairo unit and integration test sources.

## Project status and security

This repository is an engineering source release, not a security audit or a claim that the contracts are risk-free. The code is under active development. Review the source, deployment configuration, class hashes, constructor arguments, and current on-chain contract state before interacting with any deployment.

The launchpad contract system has previously been deployed and exercised on Starknet Mainnet. That does not mean every revision in this repository is deployed, identical to the deployed classes, or independently audited. Always compare class hashes and verified source before relying on a deployed instance.

There is no open-source licence in this repository yet. Until a licence is added, standard copyright applies; publication does not grant permission to reuse or redistribute the code.

## Toolchain

- Cairo / Scarb
- Starknet Foundry (snforge)
- OpenZeppelin Contracts for Cairo

The dependency versions are recorded in Scarb.toml and Scarb.lock.

## Run tests

Install a compatible Scarb/Cairo toolchain and Starknet Foundry, then run:

~~~bash
snforge test
~~~

## Architecture notes

The factory creates a fixed-supply token and a bonding-curve sale contract. The complete initial token supply is transferred into the sale contract. Buys are quoted in STRK; sells return STRK from the sale's tracked real reserve. Virtual reserves are pricing parameters and are not real collateral.

The launch fee is configured in STRK by the factory owner. It should not be described as a live USD-equivalent fee unless a secure, independently verified price-quote mechanism is implemented.

## Responsible disclosure

If you identify a security issue, please do not publish exploit details or target live contracts. Contact the project maintainer privately first so the issue can be assessed and addressed.
