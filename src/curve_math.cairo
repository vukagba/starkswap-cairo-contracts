// Protocol cap: 1e38 base units per reserve. Two capped reserves
// multiply to at most 1e76, safely below the u256 maximum (~1.15e77).
const MAX_RESERVE: u256 = 100000000000000000000000000000000000000;

pub fn fee_amount(amount: u256, fee_bps: u256) -> u256 {
    assert(fee_bps <= 1000, 'FEE_TOO_HIGH');
    let whole = amount / 10000;
    let remainder = amount % 10000;
    whole * fee_bps + (remainder * fee_bps) / 10000
}

pub fn ceil_div(a: u256, b: u256) -> u256 {
    assert(b > 0, 'DIV_ZERO');
    let quotient = a / b;
    let remainder = a % b;
    if remainder == 0 {
        quotient
    } else {
        quotient + 1
    }
}

// Returns (new virtual STRK reserve, new virtual token reserve, token output).
pub fn buy_quote(
    virtual_strk_reserve: u256, virtual_token_reserve: u256, net_strk_in: u256,
) -> (u256, u256, u256) {
    assert(virtual_strk_reserve > 0, 'ZERO_STRK_RESERVE');
    assert(virtual_token_reserve > 0, 'ZERO_TOKEN_RESERVE');
    assert(virtual_strk_reserve <= MAX_RESERVE, 'STRK_RESERVE_TOO_HIGH');
    assert(virtual_token_reserve <= MAX_RESERVE, 'TOKEN_RESERVE_TOO_HIGH');
    assert(net_strk_in > 0, 'ZERO_INPUT');
    assert(net_strk_in <= MAX_RESERVE - virtual_strk_reserve, 'STRK_RESERVE_TOO_HIGH');

    let invariant = virtual_strk_reserve * virtual_token_reserve;
    let new_strk_reserve = virtual_strk_reserve + net_strk_in;
    let new_token_reserve = ceil_div(invariant, new_strk_reserve);
    assert(new_token_reserve < virtual_token_reserve, 'NO_TOKENS_OUT');

    (new_strk_reserve, new_token_reserve, virtual_token_reserve - new_token_reserve)
}

// Returns (new virtual STRK reserve, new virtual token reserve, gross STRK output).
pub fn sell_quote(
    virtual_strk_reserve: u256, virtual_token_reserve: u256, tokens_in: u256,
) -> (u256, u256, u256) {
    assert(virtual_strk_reserve > 0, 'ZERO_STRK_RESERVE');
    assert(virtual_token_reserve > 0, 'ZERO_TOKEN_RESERVE');
    assert(virtual_strk_reserve <= MAX_RESERVE, 'STRK_RESERVE_TOO_HIGH');
    assert(virtual_token_reserve <= MAX_RESERVE, 'TOKEN_RESERVE_TOO_HIGH');
    assert(tokens_in > 0, 'ZERO_INPUT');
    assert(tokens_in <= MAX_RESERVE - virtual_token_reserve, 'TOKEN_RESERVE_TOO_HIGH');

    let new_token_reserve = virtual_token_reserve + tokens_in;
    let invariant = virtual_strk_reserve * virtual_token_reserve;
    let new_strk_reserve = ceil_div(invariant, new_token_reserve);
    assert(new_strk_reserve < virtual_strk_reserve, 'NO_STRK_OUT');

    (new_strk_reserve, new_token_reserve, virtual_strk_reserve - new_strk_reserve)
}

#[cfg(test)]
mod tests {
    use super::{buy_quote, ceil_div, fee_amount, sell_quote};

    #[test]
    fn fee_amount_calculates_one_percent_without_overflow_prone_multiplication() {
        assert(fee_amount(10000, 100) == 100, 'BAD_ONE_PERCENT');
        assert(fee_amount(9999, 100) == 99, 'BAD_FEE_ROUNDING');
        assert(fee_amount(10000, 500) == 500, 'BAD_FIVE_PERCENT');
        assert(fee_amount(10000, 1000) == 1000, 'BAD_TEN_PERCENT');
    }

    #[test]
    fn ceil_div_rounds_up() {
        assert(ceil_div(10, 3) == 4, 'BAD_CEIL');
        assert(ceil_div(12, 3) == 4, 'BAD_EXACT');
    }

    #[test]
    fn buy_quote_moves_price_and_returns_tokens() {
        let (new_x, new_y, tokens_out) = buy_quote(1_000, 1_000_000_000, 100);
        assert(new_x == 1_100, 'BAD_NEW_X');
        assert(new_y == 909_090_910, 'BAD_NEW_Y');
        assert(tokens_out == 90_909_090, 'BAD_TOKENS_OUT');
    }

    #[test]
    fn sell_quote_never_exceeds_available_curve_input() {
        let (after_buy_x, after_buy_y, tokens_out) = buy_quote(1_000, 1_000_000_000, 100);
        let (after_sell_x, after_sell_y, gross_out) = sell_quote(
            after_buy_x, after_buy_y, tokens_out,
        );

        assert(after_sell_y == 1_000_000_000, 'BAD_SELL_Y');
        assert(gross_out <= 100, 'OVERPAID_SELL');
        assert(after_sell_x >= 1_000, 'RESERVE_BELOW_START');
    }

    #[test]
    #[should_panic]
    fn buy_rejects_reserve_growth_past_protocol_cap() {
        buy_quote(100000000000000000000000000000000000000, 1000, 1);
    }

    #[test]
    #[should_panic]
    fn sell_rejects_token_reserve_growth_past_protocol_cap() {
        sell_quote(1000, 100000000000000000000000000000000000000, 1);
    }

    #[test]
    fn tiny_trades_cannot_create_zero_or_negative_reserves() {
        let (new_x, new_y, tokens_out) = buy_quote(1_000, 1_000_000, 1);
        assert(new_x > 1_000, 'X_NOT_INCREASED');
        assert(new_y < 1_000_000, 'Y_NOT_DECREASED');
        assert(tokens_out > 0, 'ZERO_TOKENS');
    }
}
