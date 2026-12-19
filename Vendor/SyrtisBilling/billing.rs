// Syrtis tokscale-core, MIT. Cost functions copied from src/pricing/lookup.rs.
const TIERED_PRICING_THRESHOLD_128K_TOKENS: f64 = 128_000.0;
const TIERED_PRICING_THRESHOLD_200K_TOKENS: f64 = 200_000.0;
const TIERED_PRICING_THRESHOLD_256K_TOKENS: f64 = 256_000.0;
const TIERED_PRICING_THRESHOLD_272K_TOKENS: f64 = 272_000.0;
fn is_valid_price_value(value: f64) -> bool {
    value.is_finite() && value >= 0.0
}

pub struct ModelPricing {
    input_cost_per_token: Option<f64>,
    input_cost_per_token_above_128k_tokens: Option<f64>,
    input_cost_per_token_above_200k_tokens: Option<f64>,
    input_cost_per_token_above_256k_tokens: Option<f64>,
    input_cost_per_token_above_272k_tokens: Option<f64>,
    output_cost_per_token: Option<f64>,
    output_cost_per_token_above_128k_tokens: Option<f64>,
    output_cost_per_token_above_200k_tokens: Option<f64>,
    output_cost_per_token_above_256k_tokens: Option<f64>,
    output_cost_per_token_above_272k_tokens: Option<f64>,
    cache_read_input_token_cost: Option<f64>,
    cache_read_input_token_cost_above_200k_tokens: Option<f64>,
    cache_read_input_token_cost_above_272k_tokens: Option<f64>,
    cache_creation_input_token_cost: Option<f64>,
    cache_creation_input_token_cost_above_200k_tokens: Option<f64>,
}
pub fn compute_cost(
    pricing: &ModelPricing,
    input: i64,
    output: i64,
    cache_read: i64,
    cache_write: i64,
    cache_write_1h: i64,
    reasoning: i64,
) -> f64 {
    let safe_price = |opt: Option<f64>| opt.filter(|v| is_valid_price_value(*v)).unwrap_or(0.0);
    let tiered_cost = |tokens: f64, base: Option<f64>, tiers: &[(f64, Option<f64>)]| {
        let base_price = safe_price(base);
        let mut cost = 0.0;
        let mut lower_bound = 0.0;
        let mut active_price = base_price;

        for (threshold, tier_price) in tiers {
            let Some(tier_price) = tier_price.filter(|v| is_valid_price_value(*v)) else {
                continue;
            };

            if !threshold.is_finite() || *threshold <= lower_bound {
                continue;
            }

            if tokens <= *threshold {
                return cost + (tokens - lower_bound).max(0.0) * active_price;
            }

            cost += (*threshold - lower_bound) * active_price;
            lower_bound = *threshold;
            active_price = tier_price;
        }

        cost + (tokens - lower_bound).max(0.0) * active_price
    };

    let input_clamped = input.max(0) as f64;
    let output_clamped = output.max(0).saturating_add(reasoning.max(0)) as f64;
    let cache_read_clamped = cache_read.max(0) as f64;
    let cache_write_clamped = cache_write.max(0) as f64;
    // The parser already clamps this to the total, but `compute_cost` is
    // `pub` and this is the one place the subtraction happens: a caller that
    // over-reports the split would otherwise drive the 5m bucket negative,
    // and `tiered_cost` would silently clamp that to zero, dropping the whole
    // write from the bill instead of surfacing the bad input.
    let cache_write_1h_clamped = (cache_write_1h.max(0) as f64).min(cache_write_clamped);
    let cache_write_5m_clamped = cache_write_clamped - cache_write_1h_clamped;

    let input_cost = tiered_cost(
        input_clamped,
        pricing.input_cost_per_token,
        &[
            (
                TIERED_PRICING_THRESHOLD_128K_TOKENS,
                pricing.input_cost_per_token_above_128k_tokens,
            ),
            (
                TIERED_PRICING_THRESHOLD_200K_TOKENS,
                pricing.input_cost_per_token_above_200k_tokens,
            ),
            (
                TIERED_PRICING_THRESHOLD_256K_TOKENS,
                pricing.input_cost_per_token_above_256k_tokens,
            ),
            (
                TIERED_PRICING_THRESHOLD_272K_TOKENS,
                pricing.input_cost_per_token_above_272k_tokens,
            ),
        ],
    );
    let output_cost = tiered_cost(
        output_clamped,
        pricing.output_cost_per_token,
        &[
            (
                TIERED_PRICING_THRESHOLD_128K_TOKENS,
                pricing.output_cost_per_token_above_128k_tokens,
            ),
            (
                TIERED_PRICING_THRESHOLD_200K_TOKENS,
                pricing.output_cost_per_token_above_200k_tokens,
            ),
            (
                TIERED_PRICING_THRESHOLD_256K_TOKENS,
                pricing.output_cost_per_token_above_256k_tokens,
            ),
            (
                TIERED_PRICING_THRESHOLD_272K_TOKENS,
                pricing.output_cost_per_token_above_272k_tokens,
            ),
        ],
    );
    // Cache-read tiers stay limited to the 200k and 272k thresholds
    // because upstream LiteLLM does not currently declare 128k or 256k
    // cache-read pricing for any model. If upstream begins emitting
    // those keys, also add matching fields to `ModelPricing`,
    // `has_any_usable_pricing`, `has_any_valid_above_tier_value`, and
    // `has_meaningful_tier_support`; otherwise tier walks will silently
    // undercost long-context cache reads on those models.
    let cache_read_cost = tiered_cost(
        cache_read_clamped,
        pricing.cache_read_input_token_cost,
        &[
            (
                TIERED_PRICING_THRESHOLD_200K_TOKENS,
                pricing.cache_read_input_token_cost_above_200k_tokens,
            ),
            (
                TIERED_PRICING_THRESHOLD_272K_TOKENS,
                pricing.cache_read_input_token_cost_above_272k_tokens,
            ),
        ],
    );
    let cache_write_5m_cost = tiered_cost(
        cache_write_5m_clamped,
        pricing.cache_creation_input_token_cost,
        &[(
            TIERED_PRICING_THRESHOLD_200K_TOKENS,
            pricing.cache_creation_input_token_cost_above_200k_tokens,
        )],
    );
    // A 1-hour write is 2x base input where a 5-minute write is 1.25x. LiteLLM
    // does publish the 1h rate (`cache_creation_input_token_cost_above_1hr`),
    // but this tree's `ModelPricing` does not carry it, and measured on LiteLLM
    // main on 2026-10-02 every one of the 216 rows that publish it equals 2x
    // `input_cost_per_token` (all 12 that publish a 200K 1h rate match 2x the
    // 200K input rate too), so deriving it gives the same number. `tiered_cost`
    // is linear in the price, so doubling the whole result is exactly doubling
    // every tier, and the input tier ladder is reused rather than a second
    // table of pre-doubled thresholds being invented.
    //
    // Each TTL bucket walks its own tier ladder from zero. That extends the
    // approximation the function already makes -- input, cache read and cache
    // write are each tiered independently rather than against one request
    // context size -- and it matches how Anthropic bills the two writes as
    // separate line items.
    let cache_write_1h_cost = 2.0
        * tiered_cost(
            cache_write_1h_clamped,
            pricing.input_cost_per_token,
            &[
                (
                    TIERED_PRICING_THRESHOLD_128K_TOKENS,
                    pricing.input_cost_per_token_above_128k_tokens,
                ),
                (
                    TIERED_PRICING_THRESHOLD_200K_TOKENS,
                    pricing.input_cost_per_token_above_200k_tokens,
                ),
                (
                    TIERED_PRICING_THRESHOLD_256K_TOKENS,
                    pricing.input_cost_per_token_above_256k_tokens,
                ),
                (
                    TIERED_PRICING_THRESHOLD_272K_TOKENS,
                    pricing.input_cost_per_token_above_272k_tokens,
                ),
            ],
        );

    input_cost + output_cost + cache_read_cost + cache_write_5m_cost + cache_write_1h_cost
}

/// Apply a provider-documented long-context tier to the whole request. The
/// selector includes input plus cache-read tokens; output and reasoning use the
/// selected tier, while cache-write is priced independently and never selects it.
fn compute_full_session_long_context_cost(
    pricing: &ModelPricing,
    input: i64,
    output: i64,
    cache_read: i64,
    cache_write: i64,
    cache_write_1h: i64,
    reasoning: i64,
) -> f64 {
    let safe_price = |opt: Option<f64>| opt.filter(|v| is_valid_price_value(*v)).unwrap_or(0.0);
    let input_clamped = input.max(0) as f64;
    let output_clamped = output.max(0).saturating_add(reasoning.max(0)) as f64;
    let cache_read_clamped = cache_read.max(0) as f64;
    let use_long_context_rates =
        input_clamped + cache_read_clamped > TIERED_PRICING_THRESHOLD_272K_TOKENS;
    let selected_price = |base: Option<f64>, long_context: Option<f64>| {
        if use_long_context_rates {
            safe_price(
                long_context
                    .filter(|value| is_valid_price_value(*value))
                    .or(base),
            )
        } else {
            safe_price(base)
        }
    };

    let input_cost = input_clamped
        * selected_price(
            pricing.input_cost_per_token,
            pricing.input_cost_per_token_above_272k_tokens,
        );
    let output_cost = output_clamped
        * selected_price(
            pricing.output_cost_per_token,
            pricing.output_cost_per_token_above_272k_tokens,
        );
    let cache_read_cost = cache_read_clamped
        * selected_price(
            pricing.cache_read_input_token_cost,
            pricing.cache_read_input_token_cost_above_272k_tokens,
        );

    // Cache-write is an independently reported subset and does not select the
    // request's input-context tier.
    let cache_write_cost = compute_cost(pricing, 0, 0, 0, cache_write, cache_write_1h, 0);

    input_cost + output_cost + cache_read_cost + cache_write_cost
}

// Wumi ABI. Missing prices are encoded as NaN, never as free usage.
#[no_mangle]
pub unsafe extern "C" fn wumi_price_v1(rates:*const f64,len:usize,input:i64,output:i64,read:i64,write:i64,hour:i64,wide:u8)->f64 {
    if rates.is_null() || len != 15 {return f64::NAN}
    let r=std::slice::from_raw_parts(rates,len);
    let p=ModelPricing {
        input_cost_per_token: Some(r[0]).filter(|v|is_valid_price_value(*v)),
        input_cost_per_token_above_128k_tokens: Some(r[1]).filter(|v|is_valid_price_value(*v)),
        input_cost_per_token_above_200k_tokens: Some(r[2]).filter(|v|is_valid_price_value(*v)),
        input_cost_per_token_above_256k_tokens: Some(r[3]).filter(|v|is_valid_price_value(*v)),
        input_cost_per_token_above_272k_tokens: Some(r[4]).filter(|v|is_valid_price_value(*v)),
        output_cost_per_token: Some(r[5]).filter(|v|is_valid_price_value(*v)),
        output_cost_per_token_above_128k_tokens: Some(r[6]).filter(|v|is_valid_price_value(*v)),
        output_cost_per_token_above_200k_tokens: Some(r[7]).filter(|v|is_valid_price_value(*v)),
        output_cost_per_token_above_256k_tokens: Some(r[8]).filter(|v|is_valid_price_value(*v)),
        output_cost_per_token_above_272k_tokens: Some(r[9]).filter(|v|is_valid_price_value(*v)),
        cache_read_input_token_cost: Some(r[10]).filter(|v|is_valid_price_value(*v)),
        cache_read_input_token_cost_above_200k_tokens: Some(r[11]).filter(|v|is_valid_price_value(*v)),
        cache_read_input_token_cost_above_272k_tokens: Some(r[12]).filter(|v|is_valid_price_value(*v)),
        cache_creation_input_token_cost: Some(r[13]).filter(|v|is_valid_price_value(*v)),
        cache_creation_input_token_cost_above_200k_tokens: Some(r[14]).filter(|v|is_valid_price_value(*v)),
    };
    if (input>0 && p.input_cost_per_token.is_none()) || (output>0 && p.output_cost_per_token.is_none()) ||
       (read>0 && p.cache_read_input_token_cost.is_none()) || (write>hour && p.cache_creation_input_token_cost.is_none()) {return f64::NAN}
    if wide!=0 {compute_full_session_long_context_cost(&p,input,output,read,write,hour,0)}
    else {compute_cost(&p,input,output,read,write,hour,0)}
}
