# T43.3. Done

Merged as c2d6b02 (#78). zjit passes the `u128` of a failed enum construction check. This removes the
"the ZRMIR is inconsistent: a value that is not a scalar where one belongs" refusals from rust-analyzer: 16 units, 65
refusals at 672da25.

Checks on 8af9229 (the branch updated with main): local `mise run ci` exit 0, `zig build test` 944/944 steps
succeeded, and every GitHub check green.
