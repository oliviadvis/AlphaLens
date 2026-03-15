# AlphaLens

AlphaLens is an on-chain trading reputation protocol deployed on the Stacks blockchain. It ingests trade data submitted by authorized reporters and computes a portable, composable reputation score for each registered trader. The score reflects four weighted dimensions of trading behavior: win rate, average return, drawdown management, and execution quality. Once computed, a trader's reputation score lives entirely on-chain and can be read by any contract or application in the Stacks ecosystem.

---

## Table of Contents

- [Overview](#overview)
- [Features](#features)
- [Score Methodology](#score-methodology)
- [Error Codes](#error-codes)
- [Contract Reference](#contract-reference)
  - [Reporter Management](#reporter-management)
  - [Trader Registration](#trader-registration)
  - [Trade Lifecycle](#trade-lifecycle)
  - [Aggregate Historical Import](#aggregate-historical-import)
  - [Read-Only Functions](#read-only-functions)
- [Installation](#installation)
- [Running Tests](#running-tests)
- [Deployment](#deployment)
- [Architecture Notes](#architecture-notes)
- [License](#license)

---

## Overview

Traditional trading reputation lives in siloed platforms and cannot be verified or reused across applications. AlphaLens solves this by encoding a trader's track record — wins, losses, drawdowns, and execution quality — into a single on-chain score stored against their principal address.

The system operates through a reporter model. Authorized reporters (oracles, front-end applications, or trading platforms) submit trade open and close events along with execution metadata. The contract computes and stores an updated reputation score with every closed trade.

---

## Features

- Weighted composite reputation score on a 0–10000 scale (representing 0.00–100.00)
- Four scoring dimensions: win rate (40%), average return (25%), max drawdown (20%), execution quality (15%)
- Score is zeroed until a trader reaches a minimum of 5 completed trades, preventing manipulation from small sample sizes
- Authorized reporter model — only whitelisted principals can submit trade data
- Full trade records (open price, close price, direction, size, PnL, execution score) stored on-chain for auditability
- Aggregate historical import function for seeding profiles with off-chain trade history
- Read-only score breakdown function that exposes each component individually for UI and analytics use
- Score preview function for simulating outcomes without writing state
- Composable: any contract can call `get-reputation-score` to gate access, set fees, or adjust parameters based on a trader's on-chain track record

---

## Score Methodology

All scoring values use basis points (bps) where 10000 = 100%.

### Component Weights

| Component | Weight |
|---|---|
| Win Rate | 40% (4000 bps) |
| Average Return | 25% (2500 bps) |
| Max Drawdown (inverted) | 20% (2000 bps) |
| Execution Quality | 15% (1500 bps) |

### Component Calculations

**Win Rate Component**
Computed as `(winning_trades / total_trades) * 10000`, then scaled by the 40% weight.

**Average Return Component**
The average PnL per trade (in bps) is shifted from the range `[-10000, +10000]` into `[0, 20000]`, halved to `[0, 10000]`, clamped, and then scaled by the 25% weight.

**Drawdown Component**
Inverted so that lower drawdown produces a higher score: `(10000 - max_drawdown_bps)`, scaled by the 20% weight. A trader who has never experienced a drawdown scores the maximum contribution from this component.

**Execution Quality Component**
Each trade carries an execution score from 0 to 100 assigned by the reporter. The lifetime average is normalized to a 0–10000 scale and weighted at 15%.

### Minimum Trade Threshold

A score of `0` is returned for any trader with fewer than 5 completed trades. This prevents gameable scores from a single well-timed trade.

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u100 | ERR-NOT-OWNER | Caller is not the contract deployer |
| u101 | ERR-NOT-AUTHORIZED | Caller is not an active reporter |
| u102 | ERR-ALREADY-REGISTERED | Principal is already registered (reporter or trader) |
| u103 | ERR-NOT-REGISTERED | Trader has not called `register-trader` |
| u104 | ERR-INVALID-PARAMS | One or more parameters failed validation |
| u105 | ERR-TRADE-NOT-FOUND | No trade record exists for the given trade ID |
| u106 | ERR-TRADE-ALREADY-CLOSED | Attempted to close an already-closed trade |
| u107 | ERR-ZERO-AMOUNT | A price or size value of zero was provided |
| u108 | ERR-COOLDOWN-ACTIVE | Reserved for submission cooldown enforcement |
| u109 | ERR-REPORTER-NOT-FOUND | No reporter record found for the given principal |

---

## Contract Reference

### Reporter Management

Only the contract owner (`CONTRACT-OWNER`, set to the deploying principal at deploy time) can add or remove reporters.

---

#### `add-reporter`

```
(add-reporter (reporter principal)) -> (response bool uint)
```

Registers a new authorized reporter. The reporter principal will be allowed to open and close trades and submit aggregate metrics.

| Parameter | Type | Description |
|---|---|---|
| reporter | principal | The Stacks address to authorize as a reporter |

Errors: `ERR-NOT-OWNER`, `ERR-ALREADY-REGISTERED`

---

#### `remove-reporter`

```
(remove-reporter (reporter principal)) -> (response bool uint)
```

Deactivates an existing reporter. The reporter's record is retained for historical reference but the `active` flag is set to `false`, preventing further submissions.

| Parameter | Type | Description |
|---|---|---|
| reporter | principal | The Stacks address of the reporter to deactivate |

Errors: `ERR-NOT-OWNER`, `ERR-REPORTER-NOT-FOUND`

---

### Trader Registration

---

#### `register-trader`

```
(register-trader) -> (response bool uint)
```

Called by a trader to create their on-chain profile. Must be called before any trade data can be submitted for that principal. Initializes all counters and scores to zero and increments the global trader count.

No parameters. The caller's `tx-sender` is used as the trader key.

Errors: `ERR-ALREADY-REGISTERED`

---

### Trade Lifecycle

Trade data is submitted by reporters on behalf of registered traders. Each trade is assigned an auto-incrementing integer ID returned from `open-trade`.

---

#### `open-trade`

```
(open-trade
  (trader       principal)
  (asset-symbol (string-ascii 12))
  (direction    (string-ascii 5))
  (entry-price  uint)
  (size-units   uint)
) -> (response uint uint)
```

Creates a new open trade record on behalf of a registered trader. Returns the new trade ID on success.

| Parameter | Type | Description |
|---|---|---|
| trader | principal | The registered trader this trade belongs to |
| asset-symbol | string-ascii 12 | Ticker or asset identifier (e.g. "BTC-USD") |
| direction | string-ascii 5 | Must be exactly `"long"` or `"short"` |
| entry-price | uint | Entry price in arbitrary units (must be > 0) |
| size-units | uint | Position size (must be > 0) |

Errors: `ERR-NOT-AUTHORIZED`, `ERR-NOT-REGISTERED`, `ERR-ZERO-AMOUNT`, `ERR-INVALID-PARAMS`

---

#### `close-trade`

```
(close-trade
  (trade-id   uint)
  (exit-price uint)
  (exec-score uint)
) -> (response uint uint)
```

Closes an open trade, computes the trade's PnL in basis points, updates the trader's cumulative statistics (total trades, wins, losses, drawdown, execution quality sum), and recalculates the composite reputation score. Returns the updated reputation score on success.

| Parameter | Type | Description |
|---|---|---|
| trade-id | uint | The trade ID returned by `open-trade` |
| exit-price | uint | Exit price in the same units as entry-price (must be > 0) |
| exec-score | uint | Reporter-assigned execution quality score, 0–100 |

PnL is calculated as:
- Long: `(exit_price - entry_price) / entry_price * 10000`
- Short: `(entry_price - exit_price) / entry_price * 10000`

Errors: `ERR-NOT-AUTHORIZED`, `ERR-TRADE-NOT-FOUND`, `ERR-TRADE-ALREADY-CLOSED`, `ERR-ZERO-AMOUNT`, `ERR-INVALID-PARAMS`

---

### Aggregate Historical Import

---

#### `submit-aggregate-metrics`

```
(submit-aggregate-metrics
  (trader           principal)
  (trades-count     uint)
  (wins             uint)
  (losses           uint)
  (breakevens       uint)
  (total-pnl-bps    int)
  (max-drawdown-bps uint)
  (exec-quality-avg uint)
) -> (response uint uint)
```

Allows an authorized reporter to seed a registered trader's profile with aggregated historical statistics sourced from off-chain data. Overwrites the existing profile metrics. Useful for bootstrapping reputation for traders migrating from centralized platforms.

| Parameter | Type | Description |
|---|---|---|
| trader | principal | The registered trader to update |
| trades-count | uint | Total number of historical trades |
| wins | uint | Number of winning trades |
| losses | uint | Number of losing trades |
| breakevens | uint | Number of breakeven trades |
| total-pnl-bps | int | Cumulative PnL across all trades in basis points (may be negative) |
| max-drawdown-bps | uint | Worst peak-to-trough drawdown in basis points (0–10000) |
| exec-quality-avg | uint | Average execution quality score across all trades (0–100) |

The contract validates that `trades-count >= wins + losses + breakevens` and that `max-drawdown-bps <= 10000` and `exec-quality-avg <= 100`.

Errors: `ERR-NOT-AUTHORIZED`, `ERR-NOT-REGISTERED`, `ERR-INVALID-PARAMS`

---

### Read-Only Functions

---

#### `get-trader-profile`

```
(get-trader-profile (trader principal)) -> (optional {...})
```

Returns the complete trader profile map entry, including all raw counters and the current reputation score, or `none` if not registered.

---

#### `get-reputation-score`

```
(get-reputation-score (trader principal)) -> (optional uint)
```

Returns only the composite reputation score (0–10000) for the given trader. Intended for use by integrating contracts that need a lightweight reputation check.

---

#### `get-trade`

```
(get-trade (trade-id uint)) -> (optional {...})
```

Returns the full trade record for a given trade ID, including trader, reporter, asset, direction, prices, PnL, execution score, and open/close block heights.

---

#### `get-reporter-info`

```
(get-reporter-info (reporter principal)) -> (optional {...})
```

Returns the reporter record including active status, the block height they were added, and total number of reports submitted.

---

#### `is-active-reporter`

```
(is-active-reporter (reporter principal)) -> bool
```

Returns `true` if the given principal is a registered and currently active reporter, `false` otherwise.

---

#### `get-total-traders`

```
(get-total-traders) -> uint
```

Returns the total count of registered trader principals.

---

#### `get-trade-nonce`

```
(get-trade-nonce) -> uint
```

Returns the current trade ID counter. The next trade opened will receive ID `nonce + 1`.

---

#### `preview-score`

```
(preview-score
  (winning          uint)
  (total            uint)
  (total-pnl-bps    int)
  (max-drawdown-bps uint)
  (exec-quality-avg uint)
) -> uint
```

Computes and returns a hypothetical reputation score from the provided inputs without reading or writing any contract state. Useful for front-end simulations and what-if analysis.

| Parameter | Type | Description |
|---|---|---|
| winning | uint | Number of winning trades |
| total | uint | Total trade count |
| total-pnl-bps | int | Cumulative PnL in basis points |
| max-drawdown-bps | uint | Max drawdown in basis points |
| exec-quality-avg | uint | Average execution quality (0–100) |

---

#### `get-score-breakdown`

```
(get-score-breakdown (trader principal)) -> (optional {...})
```

Returns an itemized breakdown of the trader's current score showing the contribution from each component individually, along with the total score.

```
{
  win-rate-component:     uint,
  avg-return-component:   uint,
  drawdown-component:     uint,
  exec-quality-component: uint,
  total-score:            uint
}
```

---

#### `get-win-rate-bps`

```
(get-win-rate-bps (trader principal)) -> (optional uint)
```

Returns the trader's win rate expressed in basis points (0–10000), or `none` if not registered.

---

#### `get-avg-pnl-bps`

```
(get-avg-pnl-bps (trader principal)) -> (optional int)
```

Returns the trader's average PnL per trade in basis points. Can be negative. Returns `(some 0)` if the trader has no trades on record.

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for integration tests)
- A Stacks wallet with STX for mainnet or testnet deployment

### Install Clarinet

**macOS (Homebrew)**

```bash
brew install clarinet
```

**Linux / Windows (via cargo)**

```bash
cargo install clarinet
```

**Verify installation**

```bash
clarinet --version
```

### Clone and Initialize

```bash
git clone https://github.com/your-org/alphalens.git
cd alphalens
```

If you are starting from scratch rather than cloning, initialize a new Clarinet project and place the contract file in `contracts/`:

```bash
clarinet new alphalens
cd alphalens
cp /path/to/alphalens.clar contracts/alphalens.clar
```

### Project Structure

```
alphalens/
├── contracts/
│   └── alphalens.clar       # Main contract
├── tests/
│   └── alphalens_test.ts    # Clarinet integration tests
├── settings/
│   ├── Devnet.toml
│   ├── Testnet.toml
│   └── Mainnet.toml
└── Clarinet.toml
```

### Clarinet.toml Configuration

Ensure `Clarinet.toml` includes the contract entry:

```toml
[contracts.alphalens]
path = "contracts/alphalens.clar"
clarity_version = 3
epoch = "3.0"
```

---

## Running Tests

Start the integrated Clarinet console to interact with the contract in a local simnet:

```bash
clarinet console
```

Run the full test suite:

```bash
clarinet test
```

Run a specific test file:

```bash
clarinet test tests/alphalens_test.ts
```

Check contract syntax and static analysis:

```bash
clarinet check
```

### Example Console Interactions

Register a trader:

```clarinet
(contract-call? .alphalens register-trader)
```

Add a reporter (called as contract owner):

```clarinet
(contract-call? .alphalens add-reporter 'ST1PQHQKV0RJXZFY1DGX8MNSNYVE3VGZJSRTPGZGM)
```

Open a trade (called as an authorized reporter):

```clarinet
(contract-call? .alphalens open-trade
  'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG
  "BTC-USD"
  "long"
  u3000000
  u1
)
```

Close a trade:

```clarinet
(contract-call? .alphalens close-trade u1 u3150000 u85)
```

Query the reputation score:

```clarinet
(contract-call? .alphalens get-reputation-score
  'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG)
```

---

## Deployment

### Testnet

Configure `settings/Testnet.toml` with your deployer account mnemonic or private key. Then deploy:

```bash
clarinet deployments generate --testnet
clarinet deployments apply --testnet
```

Alternatively, using the Stacks CLI directly:

```bash
stx deploy_contract alphalens contracts/alphalens.clar \
  --network testnet \
  --fee 2000 \
  --nonce <your_nonce>
```

After deployment, record the contract address. It will take the form:

```
<deployer-address>.alphalens
```

### Mainnet

```bash
clarinet deployments generate --mainnet
clarinet deployments apply --mainnet
```

Post-deployment steps:

1. Verify the contract is visible on the Stacks explorer at `explorer.hiro.so`.
2. Call `add-reporter` from the deployer address to authorize the first reporter principal.
3. Coordinate with reporter integrations (oracles, trading platforms) to begin submitting trade data.
4. Confirm `register-trader` is callable and `get-total-traders` increments correctly.

### Post-Deployment Reporter Setup

The `CONTRACT-OWNER` is locked at deploy time to the `tx-sender` of the deployment transaction. All subsequent reporter additions must originate from that same address. There is no ownership transfer function; protect the deployer key carefully.

---

## Architecture Notes

**Reporter Trust Model**
AlphaLens intentionally delegates data accuracy to reporters. The contract enforces structural validity (prices > 0, exec scores 0–100, valid direction strings) but cannot verify that reported prices reflect real market data. Production deployments should integrate reporters backed by price oracle attestations or multi-sig reporter consensus.

**Score Immutability Between Trades**
The reputation score is only recalculated when a trade is closed or when `submit-aggregate-metrics` is called. The stored score reflects the state as of the last settled trade.

**Drawdown Calculation**
Drawdown is tracked as the worst percentage drop from the cumulative PnL peak. It is stored in basis points relative to the peak value. If the peak PnL is zero or negative, the drawdown is recorded as zero to avoid division errors.

**Negative PnL Handling**
The `total-pnl-bps` field uses the Clarity `int` type to accommodate negative cumulative returns. All arithmetic involving this field uses signed integer operations.

**No On-Chain Asset Transfers**
AlphaLens is a reputation and data contract only. It does not custody, transfer, or mint any fungible or non-fungible tokens. Reputation scores are stored as plain data and are not themselves tokens.

---

## License

MIT License. See `LICENSE` for details.