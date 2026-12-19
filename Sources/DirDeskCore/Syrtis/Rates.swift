enum SyrtisRateLayout {
  static let fields = [
    "input_cost_per_token", "input_cost_per_token_above_128k_tokens",
    "input_cost_per_token_above_200k_tokens", "input_cost_per_token_above_256k_tokens",
    "input_cost_per_token_above_272k_tokens", "output_cost_per_token",
    "output_cost_per_token_above_128k_tokens", "output_cost_per_token_above_200k_tokens",
    "output_cost_per_token_above_256k_tokens", "output_cost_per_token_above_272k_tokens",
    "cache_read_input_token_cost", "cache_read_input_token_cost_above_200k_tokens",
    "cache_read_input_token_cost_above_272k_tokens", "cache_creation_input_token_cost",
    "cache_creation_input_token_cost_above_200k_tokens",
  ]
  static let wide: Set<String> = [
    "gpt-5.4",
    "gpt-5.4-2026-03-05",
    "gpt-5.4-pro",
    "gpt-5.4-pro-2026-03-05",
    "gpt-5.5",
    "gpt-5.5-2026-04-23",
    "gpt-5.6",
    "gpt-5.6-sol",
    "gpt-5.6-terra",
    "gpt-5.6-luna",
    "gpt-6-astra",
    "gpt-6-sol",
    "gpt-6-luna",
    "gpt-6.1-sol",
    "gpt-6.1-sol-2026-09-29",
    "gpt-6.2-astra",
    "gpt-6.2-sol",
  ]
}
