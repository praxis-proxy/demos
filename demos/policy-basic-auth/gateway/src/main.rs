// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Praxis Contributors

//! Praxis gateway for the policy-basic-auth demo: the stock server at a pinned
//! commit (see `Cargo.toml`).

use std::process::ExitCode;

use praxis_core::config::{Config, ConfigFile, DEFAULT_CONFIG};

/// Run the server on the config named by `-c`/`--config` or `PRAXIS_CONFIG`.
fn main() -> ExitCode {
    praxis::install_crypto_provider();

    let explicit = std::env::args()
        .skip_while(|arg| arg != "-c" && arg != "--config")
        .nth(1)
        .or_else(|| std::env::var("PRAXIS_CONFIG").ok());
    let config_file = praxis::resolve_config_path(explicit.as_deref())
        .as_deref()
        .map(ConfigFile::read)
        .transpose()
        .unwrap_or_else(|error| praxis::fatal(&error));
    let (config, warnings) = praxis::with_bootstrap_logging(|| {
        let yaml = config_file
            .as_ref()
            .map_or(DEFAULT_CONFIG, |file| file.content.as_str());
        Config::from_yaml_with_deprecations(yaml)
    })
    .unwrap_or_else(|error| praxis::fatal(&error));

    let tracing_guard = praxis::init_tracing(&config).unwrap_or_else(|error| praxis::fatal(&error));
    warnings.emit();
    let log_level = Some(tracing_guard.log_level_state());
    let log_output = config.runtime.logging.output;
    let _tracing_guard = tracing_guard;
    praxis::try_run_server(config, config_file, log_level).map_or_else(
        |error| praxis::report_fatal(&error, log_output),
        |()| ExitCode::SUCCESS,
    )
}
