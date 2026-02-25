# StableCore

StableCore is an automated market maker (AMM) pool for Bitcoin-backed stablecoins deployed on the Stacks blockchain. It implements the StableSwap invariant to provide low-slippage swaps between price-stable synthetic derivatives and includes a cross-chain liquidity engine that ensures synthetic assets remain redeemable for their underlying Bitcoin-backed value.

---

## Features

- **StableSwap AMM** — Uses the Curve Finance StableSwap invariant with a configurable amplification coefficient for near-zero slippage between pegged assets.
- **Bitcoin-backed redemption** — Emits structured on-chain events that off-chain bridge relayers use to settle Bitcoin-side redemption transactions.
- **Oracle-gated operations** — All swaps, liquidity deposits, and redemptions require a fresh oracle price feed within a configurable staleness window.
- **Peg-deviation protection** — Swaps and redemptions are blocked if the oracle price drifts more than 5% from parity.
- **Collateral management** — Tracks on-chain collateral deposits backing synthetic positions and enforces a minimum collateral ratio on withdrawals.
- **Split fee model** — Each swap splits fees between LP providers (reserve accrual) and a protocol treasury (20% of the total swap fee).
- **Per-pool pause controls** — Individual pools and global contract operations can be independently paused by the contract owner.
- **Volume and fee statistics** — Cumulative swap volume and fee totals are recorded per pool.

---

## Contract Functions

### Read-Only

| Function | Parameters | Description |
|---|---|---|
| `get-pool` | `pool-id: uint` | Returns full pool metadata for the given pool ID. |
| `get-lp-balance` | `pool-id: uint`, `holder: principal` | Returns the LP token balance for a holder in a pool. |
| `get-oracle` | `key: string-ascii 32` | Returns the stored price and last-updated block for an oracle key. |
| `get-collateral` | `depositor: principal`, `pool-id: uint` | Returns the collateral deposit record for a depositor in a pool. |
| `get-pool-volume` | `pool-id: uint` | Returns cumulative volume and fee totals for a pool. |
| `is-oracle-authorized` | `oracle: principal` | Returns true if the given principal is an authorized price oracle. |
| `quote-swap` | `pool-id: uint`, `a-to-b: bool`, `amount-in: uint` | Previews swap output, protocol fee, LP fee, and price impact without executing. |
| `quote-add-liquidity` | `pool-id: uint`, `amount-a: uint`, `amount-b: uint` | Previews the LP tokens that would be minted for a given deposit. |
| `get-contract-paused` | — | Returns whether the contract is globally paused. |
| `get-redemptions-paused` | — | Returns whether the redemption pathway is paused. |
| `get-protocol-fee-address` | — | Returns the current protocol fee recipient address. |
| `get-pool-count` | — | Returns the total number of pools created. |
| `get-accumulated-fees` | — | Returns the unclaimed accumulated protocol fees for both token sides. |

---

### Oracle Management

| Function | Parameters | Description |
|---|---|---|
| `set-oracle-authorized` | `oracle: principal`, `active: bool` | Grants or revokes price-feed authorization for an oracle principal. Owner only. |
| `update-oracle-price` | `key: string-ascii 32`, `price: uint` | Pushes a new price for an oracle key. Caller must be an authorized oracle. Price is expressed in PRECISION units (1,000,000 = 1.0). |

---

### Pool Management

| Function | Parameters | Description |
|---|---|---|
| `set-creator-authorized` | `creator: principal`, `active: bool` | Grants or revokes pool-creation authorization. Owner only. |
| `create-pool` | `token-a: principal`, `token-b: principal`, `amplification: uint`, `swap-fee-bps: uint`, `collateral-ratio: uint`, `oracle-key: string-ascii 32` | Creates a new two-asset StableSwap pool. Amplification must be between 1 and 1,000,000. Swap fee is in basis points, maximum 200 (2%). Collateral ratio is in basis points, minimum 10,000 (100%). |
| `set-pool-paused` | `pool-id: uint`, `paused: bool` | Pauses or unpauses a specific pool. Owner only. |
| `update-amplification` | `pool-id: uint`, `new-amp: uint` | Updates the StableSwap amplification coefficient for a pool. Owner only. |
| `update-swap-fee` | `pool-id: uint`, `new-fee-bps: uint` | Updates the swap fee for a pool in basis points. Maximum 200 (2%). Owner only. |

---

### Liquidity Provision

| Function | Parameters | Description |
|---|---|---|
| `add-liquidity` | `pool-id: uint`, `amount-a: uint`, `amount-b: uint`, `min-lp: uint` | Deposits token-a and token-b to receive LP shares. The first deposit seeds the pool and permanently locks MIN-LIQUIDITY (1,000) shares. Subsequent deposits are pro-rata. Reverts if minted LP tokens fall below `min-lp`. Returns the number of LP tokens minted. |
| `remove-liquidity` | `pool-id: uint`, `lp-amount: uint`, `min-a: uint`, `min-b: uint` | Burns LP shares and withdraws a proportional slice of each reserve. Reverts if output amounts fall below `min-a` or `min-b`. Returns `{ out-a, out-b }`. |

---

### Swap

| Function | Parameters | Description |
|---|---|---|
| `swap` | `pool-id: uint`, `a-to-b: bool`, `amount-in: uint`, `min-out: uint` | Swaps token-a for token-b or vice versa using the StableSwap invariant. LP fees accrue directly to pool reserves. Protocol fees are tracked in global accumulators. Reverts if net output falls below `min-out`. Returns the net output amount. |

---

### Collateral Management

| Function | Parameters | Description |
|---|---|---|
| `deposit-collateral` | `pool-id: uint`, `amount: uint` | Records a collateral deposit that backs synthetic positions in a pool. Emits an event for off-chain accounting. Returns `true` on success. |
| `withdraw-collateral` | `pool-id: uint`, `amount: uint` | Withdraws collateral provided the remaining balance satisfies the pool's minimum collateral ratio relative to the caller's LP exposure. Returns `true` on success. |

---

### Redemption

| Function | Parameters | Description |
|---|---|---|
| `initiate-redemption` | `pool-id: uint`, `amount: uint`, `a-side: bool` | Initiates a redemption of synthetic stablecoin tokens for BTC-backed value. Emits a structured event that off-chain bridge relayers use to settle the corresponding Bitcoin-side transaction. Returns the calculated BTC value of the redemption. |

---

### Admin / Governance

| Function | Parameters | Description |
|---|---|---|
| `set-contract-paused` | `paused: bool` | Pauses or resumes all contract operations globally. Owner only. |
| `set-redemptions-paused` | `paused: bool` | Pauses or resumes the redemption pathway independently of the main pause. Owner only. |
| `set-protocol-fee-address` | `new-address: principal` | Updates the address that receives protocol fees. Owner only. |
| `claim-protocol-fees` | — | Resets accumulated protocol fee counters and emits a claim event for off-chain settlement. Owner only. Returns `{ fees-a, fees-b }`. |

---

## Error Codes

| Code | Constant | Description |
|---|---|---|
| u100 | ERR-NOT-AUTHORIZED | Caller is not the contract owner or an authorized principal. |
| u101 | ERR-POOL-NOT-FOUND | The requested pool ID does not exist. |
| u102 | ERR-POOL-ALREADY-EXISTS | A pool with these parameters already exists. |
| u103 | ERR-ZERO-AMOUNT | An amount of zero was provided where a positive value is required. |
| u104 | ERR-SLIPPAGE-EXCEEDED | Output amount fell below the caller's minimum threshold. |
| u105 | ERR-INSUFFICIENT-BALANCE | Caller does not hold enough LP tokens or collateral. |
| u106 | ERR-INSUFFICIENT-LIQUIDITY | Pool reserves are too low to fulfill the request. |
| u107 | ERR-INVALID-RATIO | A ratio or fee parameter is out of the allowed range. |
| u108 | ERR-POOL-PAUSED | The pool or contract is currently paused. |
| u109 | ERR-ORACLE-STALE | The oracle price has not been updated within the last 144 blocks (~24 hours). |
| u110 | ERR-PEG-DEVIATION | Oracle price has deviated more than 5% from parity. |
| u111 | ERR-INVALID-TOKEN | token-a and token-b must be distinct principals. |
| u112 | ERR-OVERFLOW | An arithmetic overflow was detected. |
| u113 | ERR-BELOW-MIN-LIQUIDITY | Computed LP mint is zero or below the minimum threshold. |
| u114 | ERR-REDEMPTION-PAUSED | The redemption pathway is currently paused. |
| u115 | ERR-COLLATERAL-RATIO | Remaining collateral would fall below the required ratio. |

---

## Key Constants

| Constant | Value | Description |
|---|---|---|
| PRECISION | 1,000,000 | Fixed-point scale for prices and ratios (6 decimal places). |
| BPS-DENOMINATOR | 10,000 | Basis point denominator for fee calculations. |
| MIN-LIQUIDITY | 1,000 | LP tokens permanently locked on the initial deposit to prevent division-by-zero attacks. |
| MAX-ORACLE-AGE | 144 blocks | Maximum age of a valid oracle price (~24 hours on Stacks). |
| MAX-PEG-DEVIATION | 500 bps | Maximum allowable price drift from 1.0 before operations are blocked (5%). |
| DEFAULT-SWAP-FEE | 30 bps | Default swap fee for non-stable pairs (0.30%). |
| DEFAULT-STABLE-FEE | 4 bps | Reference stable-swap fee (0.04%). |
| PROTOCOL-FEE-SHARE | 2,000 bps | Fraction of swap fee routed to the protocol treasury (20%). |
| MAX-AMP | 1,000,000 | Maximum amplification coefficient. |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- [Node.js](https://nodejs.org/) v18 or later (for test tooling)
- [Git](https://git-scm.com/)

### Setup

Clone the repository and install Clarinet:

```sh
git clone https://github.com/your-org/stablecore.git
cd stablecore
```

Install Clarinet via Homebrew (macOS/Linux):

```sh
brew install clarinet
```

Or via the installer script:

```sh
curl -L https://github.com/hirosystems/clarinet/releases/latest/download/clarinet-linux-x64.tar.gz | tar xz
sudo mv clarinet /usr/local/bin
```

Verify the installation:

```sh
clarinet --version
```

### Project Structure

```
stablecore/
├── contracts/
│   └── stablecore.clar
├── tests/
│   └── stablecore_test.ts
├── settings/
│   ├── Devnet.toml
│   ├── Testnet.toml
│   └── Mainnet.toml
└── Clarinet.toml
```

### Check and Test

Validate contract syntax:

```sh
clarinet check
```

Run the test suite:

```sh
clarinet test
```

Launch an interactive REPL with the contract deployed:

```sh
clarinet console
```

---

## Deployment

### Devnet (Local)

Start a local Stacks devnet:

```sh
clarinet devnet start
```

The contract is automatically deployed to the devnet according to the order defined in `Clarinet.toml`. The deployer address is the `CONTRACT-OWNER` and the initial `tx-sender` captured at deployment time.

### Testnet

Configure your deployer account mnemonic in `settings/Testnet.toml`, then deploy:

```sh
clarinet deployments apply --testnet
```

Confirm the deployment on the [Stacks Testnet Explorer](https://explorer.hiro.so/?chain=testnet).

### Mainnet

Review and finalize `settings/Mainnet.toml` with a funded deployer address. Deployment to mainnet requires STX for transaction fees.

```sh
clarinet deployments apply --mainnet
```

Confirm the deployment on the [Stacks Mainnet Explorer](https://explorer.hiro.so/).

---

## Post-Deployment Configuration

After deploying the contract, complete the following setup steps using the contract owner wallet.

**1. Authorize an oracle principal:**

```clarity
(contract-call? .stablecore set-oracle-authorized 'SP_ORACLE_ADDRESS true)
```

**2. Push an initial oracle price** (called from the authorized oracle):

```clarity
(contract-call? .stablecore update-oracle-price "BTC-USD" u1000000)
```

**3. Authorize a pool creator (optional, owner can also create pools directly):**

```clarity
(contract-call? .stablecore set-creator-authorized 'SP_CREATOR_ADDRESS true)
```

**4. Create the first pool:**

```clarity
(contract-call? .stablecore create-pool
  'SP_TOKEN_A_CONTRACT
  'SP_TOKEN_B_CONTRACT
  u100        ;; amplification coefficient
  u30         ;; swap fee: 0.30% in bps
  u15000      ;; collateral ratio: 150% in bps
  "BTC-USD"   ;; oracle key
)
```

**5. Seed the pool with initial liquidity:**

```clarity
(contract-call? .stablecore add-liquidity
  u1          ;; pool-id returned by create-pool
  u1000000    ;; amount-a (1.0 in PRECISION units)
  u1000000    ;; amount-b
  u0          ;; min-lp (set appropriately for production)
)
```

---

## Security Considerations

- The contract uses integer arithmetic throughout. All division operations truncate toward zero; callers should account for rounding when computing expected outputs off-chain.
- The `compute-d` and `get-y` functions perform a fixed number of Newton-Raphson iterations (5). For pools with extreme imbalances or very low amplification the result may be less precise; validate with `quote-swap` before executing large swaps.
- `initiate-redemption` only emits an event. Actual token custody and Bitcoin-side settlement are handled by an off-chain bridge. Do not treat the emitted `btc-value` as a guarantee of settlement without a functioning relayer.
- `claim-protocol-fees` resets the on-chain accumulators. Coordinate off-chain token transfers before calling to avoid losing the settlement record.
- `CONTRACT-OWNER` is set to `tx-sender` at deploy time and cannot be changed on-chain. Use a multi-sig principal as the deployer for production deployments.

---

## License

MIT