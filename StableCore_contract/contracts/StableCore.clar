;; StableCore
;; AMM pool for Bitcoin-backed stablecoins.
;; Cross-chain liquidity engine ensuring price-stable synthetic derivatives
;; remain redeemable on Stacks.

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-POOL-NOT-FOUND        (err u101))
(define-constant ERR-POOL-ALREADY-EXISTS   (err u102))
(define-constant ERR-ZERO-AMOUNT           (err u103))
(define-constant ERR-SLIPPAGE-EXCEEDED     (err u104))
(define-constant ERR-INSUFFICIENT-BALANCE  (err u105))
(define-constant ERR-INSUFFICIENT-LIQUIDITY (err u106))
(define-constant ERR-INVALID-RATIO         (err u107))
(define-constant ERR-POOL-PAUSED           (err u108))
(define-constant ERR-ORACLE-STALE          (err u109))
(define-constant ERR-PEG-DEVIATION         (err u110))
(define-constant ERR-INVALID-TOKEN         (err u111))
(define-constant ERR-OVERFLOW              (err u112))
(define-constant ERR-BELOW-MIN-LIQUIDITY   (err u113))
(define-constant ERR-REDEMPTION-PAUSED     (err u114))
(define-constant ERR-COLLATERAL-RATIO      (err u115))

;; Precision constants
(define-constant PRECISION           u1000000)   ;; 6 decimals
(define-constant BPS-DENOMINATOR     u10000)     ;; basis points
(define-constant MIN-LIQUIDITY       u1000)      ;; minimum LP tokens locked on first deposit
(define-constant MAX-ORACLE-AGE      u144)       ;; ~24 hours in Stacks blocks
(define-constant MAX-PEG-DEVIATION   u500)       ;; 5% max peg drift in bps
(define-constant DEFAULT-SWAP-FEE    u30)        ;; 0.30% in bps
(define-constant DEFAULT-STABLE-FEE  u4)         ;; 0.04% in bps (stableswap reference)
(define-constant PROTOCOL-FEE-SHARE  u2000)      ;; 20% of swap fee goes to protocol
(define-constant A-PRECISION         u100)       ;; amplification precision factor
(define-constant MAX-AMP             u1000000)   ;; max amplification coefficient
(define-constant N-COINS             u2)         ;; two-asset pools

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var contract-paused       bool false)
(define-data-var redemptions-paused    bool false)
(define-data-var protocol-fee-address  principal CONTRACT-OWNER)
(define-data-var pool-count            uint u0)
(define-data-var total-protocol-fees-a uint u0)
(define-data-var total-protocol-fees-b uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; Pool registry: pool-id -> pool metadata
(define-map pools
  { pool-id: uint }
  {
    token-a:          principal,   ;; first stablecoin / synthetic
    token-b:          principal,   ;; second stablecoin / synthetic
    reserve-a:        uint,
    reserve-b:        uint,
    total-lp-supply:  uint,
    amplification:    uint,        ;; StableSwap amplification coefficient
    swap-fee-bps:     uint,
    paused:           bool,
    collateral-ratio: uint,        ;; required collateral ratio in bps (e.g. 15000 = 150%)
    oracle-key:       (string-ascii 32),
    created-at:       uint
  }
)

;; LP token balances: pool-id, holder -> lp-amount
(define-map lp-balances
  { pool-id: uint, holder: principal }
  { balance: uint }
)

;; Oracle price feeds: key -> price + last-update block
(define-map oracle-prices
  { key: (string-ascii 32) }
  {
    price:       uint,   ;; price in PRECISION units (1000000 = 1.0)
    updated-at:  uint    ;; stacks-block-height when last updated
  }
)

;; Collateral deposits backing synthetic positions
(define-map collateral-deposits
  { depositor: principal, pool-id: uint }
  {
    amount:        uint,
    last-updated:  uint
  }
)

;; Authorized price oracle principals
(define-map authorized-oracles
  { oracle: principal }
  { active: bool }
)

;; Authorized pool creator principals
(define-map authorized-creators
  { creator: principal }
  { active: bool }
)

;; Cumulative swap volume and fee stats per pool
(define-map pool-volumes
  { pool-id: uint }
  {
    volume-a: uint,
    volume-b: uint,
    fee-a:    uint,
    fee-b:    uint
  }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

;; Fixed-point multiply-then-divide: (x * y) / denom
(define-private (mul-div (x uint) (y uint) (denom uint))
  (/ (* x y) denom)
)

;; Absolute difference of two uints
(define-private (abs-diff (a uint) (b uint))
  (if (>= a b) (- a b) (- b a))
)

;; Compute the StableSwap invariant D using Newton-Raphson (5 iterations).
;; Based on Curve Finance's formula for n = 2 coins.
;; D satisfies: A*n^n*(x0+x1) + D = A*n^n*D + D^(n+1)/(n^n * x0*x1)
(define-private (compute-d (amp uint) (x0 uint) (x1 uint))
  (let (
    (s (+ x0 x1))
  )
  (if (is-eq s u0)
    u0
    (let (
      (ann   (* amp N-COINS))
      (d0    s)
      ;; Newton step helper: given current D estimate, compute next
      ;; dp = D^3 / (n^2 * x0 * x1)  (product term for n=2)
      ;; d_next = (ann*s + dp*n) * d / ((ann-1)*d + (n+1)*dp)
      (dp0   (/ (* (* d0 d0) d0) (* N-COINS (* N-COINS (* x0 (+ x1 u1))))))
      (d1    (/ (* (+ (* ann s) (* dp0 N-COINS)) d0)
                (+ (* (- ann u1) d0) (* (+ N-COINS u1) dp0))))
      (dp1   (/ (* (* d1 d1) d1) (* N-COINS (* N-COINS (* x0 (+ x1 u1))))))
      (d2    (/ (* (+ (* ann s) (* dp1 N-COINS)) d1)
                (+ (* (- ann u1) d1) (* (+ N-COINS u1) dp1))))
      (dp2   (/ (* (* d2 d2) d2) (* N-COINS (* N-COINS (* x0 (+ x1 u1))))))
      (d3    (/ (* (+ (* ann s) (* dp2 N-COINS)) d2)
                (+ (* (- ann u1) d2) (* (+ N-COINS u1) dp2))))
      (dp3   (/ (* (* d3 d3) d3) (* N-COINS (* N-COINS (* x0 (+ x1 u1))))))
      (d4    (/ (* (+ (* ann s) (* dp3 N-COINS)) d3)
                (+ (* (- ann u1) d3) (* (+ N-COINS u1) dp3))))
      (dp4   (/ (* (* d4 d4) d4) (* N-COINS (* N-COINS (* x0 (+ x1 u1))))))
      (d5    (/ (* (+ (* ann s) (* dp4 N-COINS)) d4)
                (+ (* (- ann u1) d4) (* (+ N-COINS u1) dp4))))
    )
    d5
    ))
  )
)

;; Given D and the balance of token x0, solve for the new balance of token x1.
;; Newton-Raphson on: y^2 + (b - D)*y - c = 0
;; where b = x0 + D/ann, c = D^3 / (n^2 * x0 * ann)
(define-private (get-y (amp uint) (x0 uint) (d uint))
  (let (
    (ann  (* amp N-COINS))
    (c    (/ (* (* d d) d) (* (* N-COINS N-COINS) (* x0 ann))))
    (b    (+ x0 (/ d ann)))
    (y0   d)
    (y1   (/ (+ (* y0 y0) c) (+ (* u2 y0) (if (> b d) (- b d) u1))))
    (y2   (/ (+ (* y1 y1) c) (+ (* u2 y1) (if (> b d) (- b d) u1))))
    (y3   (/ (+ (* y2 y2) c) (+ (* u2 y2) (if (> b d) (- b d) u1))))
    (y4   (/ (+ (* y3 y3) c) (+ (* u2 y3) (if (> b d) (- b d) u1))))
    (y5   (/ (+ (* y4 y4) c) (+ (* u2 y4) (if (> b d) (- b d) u1))))
  )
  y5
  )
)

;; Compute raw output amount for a swap using the StableSwap invariant.
(define-private (stableswap-out (amp uint) (reserve-in uint) (reserve-out uint) (amount-in uint))
  (let (
    (d         (compute-d amp reserve-in reserve-out))
    (new-in    (+ reserve-in amount-in))
    (new-out   (get-y amp new-in d))
    (raw-out   (if (> reserve-out new-out) (- reserve-out new-out) u0))
  )
  raw-out
  )
)

;; Split a gross output amount into net-out, protocol-fee, and lp-fee.
(define-private (apply-fee (amount uint) (fee-bps uint))
  (let (
    (total-fee    (mul-div amount fee-bps BPS-DENOMINATOR))
    (protocol-fee (mul-div total-fee PROTOCOL-FEE-SHARE BPS-DENOMINATOR))
    (lp-fee       (- total-fee protocol-fee))
    (net-out      (- amount total-fee))
  )
  { net-out: net-out, protocol-fee: protocol-fee, lp-fee: lp-fee }
  )
)

;; Return true if the oracle entry for key was updated within MAX-ORACLE-AGE blocks.
(define-private (oracle-fresh? (key (string-ascii 32)))
  (match (map-get? oracle-prices { key: key })
    entry (< (- stacks-block-height (get updated-at entry)) MAX-ORACLE-AGE)
    false
  )
)

;; Retrieve oracle price, returning 0 if no entry exists.
(define-private (get-oracle-price (key (string-ascii 32)))
  (match (map-get? oracle-prices { key: key })
    entry (get price entry)
    u0
  )
)

;; Return true if price is within MAX-PEG-DEVIATION bps of 1.0 (PRECISION).
(define-private (within-peg? (price uint))
  (let (
    (deviation (abs-diff price PRECISION))
    (max-dev   (mul-div PRECISION MAX-PEG-DEVIATION BPS-DENOMINATOR))
  )
  (<= deviation max-dev)
  )
)

;; Calculate LP tokens to mint when adding liquidity.
;; First deposit uses geometric mean minus MIN-LIQUIDITY burn.
;; Subsequent deposits are pro-rata on the minimum of the two ratios.
(define-private (compute-lp-mint
  (total-lp  uint)
  (reserve-a uint)
  (reserve-b uint)
  (amount-a  uint)
  (amount-b  uint)
)
  (if (is-eq total-lp u0)
    (let (
      (sqrt-val (sqrti (* amount-a amount-b)))
    )
    (if (> sqrt-val MIN-LIQUIDITY)
      (- sqrt-val MIN-LIQUIDITY)
      u0
    ))
    (let (
      (lp-a (mul-div amount-a total-lp reserve-a))
      (lp-b (mul-div amount-b total-lp reserve-b))
    )
    (if (<= lp-a lp-b) lp-a lp-b)
    )
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

(define-read-only (get-pool (pool-id uint))
  (map-get? pools { pool-id: pool-id })
)

(define-read-only (get-lp-balance (pool-id uint) (holder principal))
  (default-to u0
    (get balance (map-get? lp-balances { pool-id: pool-id, holder: holder }))
  )
)

(define-read-only (get-oracle (key (string-ascii 32)))
  (map-get? oracle-prices { key: key })
)

(define-read-only (get-collateral (depositor principal) (pool-id uint))
  (map-get? collateral-deposits { depositor: depositor, pool-id: pool-id })
)

(define-read-only (get-pool-volume (pool-id uint))
  (map-get? pool-volumes { pool-id: pool-id })
)

(define-read-only (is-oracle-authorized (oracle principal))
  (default-to false
    (get active (map-get? authorized-oracles { oracle: oracle }))
  )
)

;; Preview the output of a swap without executing it.
(define-read-only (quote-swap
  (pool-id   uint)
  (a-to-b    bool)
  (amount-in uint)
)
  (match (map-get? pools { pool-id: pool-id })
    pool
    (let (
      (amp       (get amplification pool))
      (fee-bps   (get swap-fee-bps pool))
      (res-a     (get reserve-a pool))
      (res-b     (get reserve-b pool))
      (gross-out (if a-to-b
                   (stableswap-out amp res-a res-b amount-in)
                   (stableswap-out amp res-b res-a amount-in)))
      (fee-info  (apply-fee gross-out fee-bps))
    )
    (ok {
      amount-out:   (get net-out fee-info),
      protocol-fee: (get protocol-fee fee-info),
      lp-fee:       (get lp-fee fee-info),
      price-impact: (if (> amount-in u0)
                      (mul-div (abs-diff gross-out amount-in) PRECISION amount-in)
                      u0)
    }))
    (err ERR-POOL-NOT-FOUND)
  )
)

;; Preview LP tokens minted for a given deposit.
(define-read-only (quote-add-liquidity
  (pool-id  uint)
  (amount-a uint)
  (amount-b uint)
)
  (match (map-get? pools { pool-id: pool-id })
    pool
    (ok (compute-lp-mint
          (get total-lp-supply pool)
          (get reserve-a pool)
          (get reserve-b pool)
          amount-a
          amount-b))
    (err ERR-POOL-NOT-FOUND)
  )
)

(define-read-only (get-contract-paused)     (var-get contract-paused))
(define-read-only (get-redemptions-paused)  (var-get redemptions-paused))
(define-read-only (get-protocol-fee-address) (var-get protocol-fee-address))
(define-read-only (get-pool-count)          (var-get pool-count))
(define-read-only (get-accumulated-fees)
  { fees-a: (var-get total-protocol-fees-a), fees-b: (var-get total-protocol-fees-b) }
)

;; ============================================================
;; ORACLE MANAGEMENT
;; ============================================================

;; Grant or revoke oracle price-feed permissions.
(define-public (set-oracle-authorized (oracle principal) (active bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-set authorized-oracles { oracle: oracle } { active: active })
    (ok true)
  )
)

;; Push a new price for an oracle key. Only authorized oracles may call.
(define-public (update-oracle-price (key (string-ascii 32)) (price uint))
  (begin
    (asserts! (is-oracle-authorized tx-sender) ERR-NOT-AUTHORIZED)
    (asserts! (> price u0) ERR-ZERO-AMOUNT)
    (map-set oracle-prices
      { key: key }
      { price: price, updated-at: stacks-block-height }
    )
    (ok true)
  )
)

;; ============================================================
;; POOL MANAGEMENT
;; ============================================================

;; Grant or revoke pool-creation permissions.
(define-public (set-creator-authorized (creator principal) (active bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (map-set authorized-creators { creator: creator } { active: active })
    (ok true)
  )
)

;; Create a new AMM pool for two Bitcoin-backed stablecoins.
(define-public (create-pool
  (token-a          principal)
  (token-b          principal)
  (amplification    uint)
  (swap-fee-bps     uint)
  (collateral-ratio uint)
  (oracle-key       (string-ascii 32))
)
  (let (
    (caller  tx-sender)
    (pool-id (+ (var-get pool-count) u1))
  )
  (asserts! (not (var-get contract-paused)) ERR-POOL-PAUSED)
  (asserts!
    (or
      (is-eq caller CONTRACT-OWNER)
      (default-to false (get active (map-get? authorized-creators { creator: caller })))
    )
    ERR-NOT-AUTHORIZED
  )
  (asserts! (not (is-eq token-a token-b)) ERR-INVALID-TOKEN)
  (asserts! (> amplification u0)           ERR-ZERO-AMOUNT)
  (asserts! (<= amplification MAX-AMP)     ERR-INVALID-RATIO)
  (asserts! (<= swap-fee-bps u200)         ERR-INVALID-RATIO)        ;; max 2% fee
  (asserts! (>= collateral-ratio u10000)   ERR-COLLATERAL-RATIO)     ;; min 100% collateral
  (map-set pools { pool-id: pool-id }
    {
      token-a:          token-a,
      token-b:          token-b,
      reserve-a:        u0,
      reserve-b:        u0,
      total-lp-supply:  u0,
      amplification:    amplification,
      swap-fee-bps:     swap-fee-bps,
      paused:           false,
      collateral-ratio: collateral-ratio,
      oracle-key:       oracle-key,
      created-at:       stacks-block-height
    }
  )
  (map-set pool-volumes { pool-id: pool-id }
    { volume-a: u0, volume-b: u0, fee-a: u0, fee-b: u0 }
  )
  (var-set pool-count pool-id)
  (print { event: "pool-created", pool-id: pool-id, token-a: token-a, token-b: token-b,
           amplification: amplification, oracle-key: oracle-key })
  (ok pool-id)
  )
)

;; Pause or unpause a specific pool.
(define-public (set-pool-paused (pool-id uint) (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (match (map-get? pools { pool-id: pool-id })
      pool
      (begin
        (map-set pools { pool-id: pool-id } (merge pool { paused: paused }))
        (ok true)
      )
      ERR-POOL-NOT-FOUND
    )
  )
)

;; Update the amplification coefficient for a pool.
(define-public (update-amplification (pool-id uint) (new-amp uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (> new-amp u0)         ERR-ZERO-AMOUNT)
    (asserts! (<= new-amp MAX-AMP)   ERR-INVALID-RATIO)
    (match (map-get? pools { pool-id: pool-id })
      pool
      (begin
        (map-set pools { pool-id: pool-id } (merge pool { amplification: new-amp }))
        (print { event: "amp-updated", pool-id: pool-id, new-amp: new-amp })
        (ok true)
      )
      ERR-POOL-NOT-FOUND
    )
  )
)

;; Update the swap fee for a pool (max 2%).
(define-public (update-swap-fee (pool-id uint) (new-fee-bps uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (asserts! (<= new-fee-bps u200) ERR-INVALID-RATIO)
    (match (map-get? pools { pool-id: pool-id })
      pool
      (begin
        (map-set pools { pool-id: pool-id } (merge pool { swap-fee-bps: new-fee-bps }))
        (ok true)
      )
      ERR-POOL-NOT-FOUND
    )
  )
)

;; ============================================================
;; LIQUIDITY PROVISION
;; ============================================================

;; Deposit token-a and token-b to receive LP shares.
;; On the first deposit the pool is seeded and MIN-LIQUIDITY shares are permanently locked.
(define-public (add-liquidity
  (pool-id  uint)
  (amount-a uint)
  (amount-b uint)
  (min-lp   uint)
)
  (let (
    (caller tx-sender)
  )
  (asserts! (not (var-get contract-paused)) ERR-POOL-PAUSED)
  (asserts! (> amount-a u0) ERR-ZERO-AMOUNT)
  (asserts! (> amount-b u0) ERR-ZERO-AMOUNT)
  (match (map-get? pools { pool-id: pool-id })
    pool
    (begin
      (asserts! (not (get paused pool)) ERR-POOL-PAUSED)
      (asserts! (oracle-fresh? (get oracle-key pool)) ERR-ORACLE-STALE)
      (asserts! (within-peg? (get-oracle-price (get oracle-key pool))) ERR-PEG-DEVIATION)
      (let (
        (res-a    (get reserve-a pool))
        (res-b    (get reserve-b pool))
        (total-lp (get total-lp-supply pool))
        (lp-mint  (compute-lp-mint total-lp res-a res-b amount-a amount-b))
      )
      (asserts! (>= lp-mint min-lp) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> lp-mint u0)      ERR-BELOW-MIN-LIQUIDITY)
      (map-set pools { pool-id: pool-id }
        (merge pool {
          reserve-a:       (+ res-a amount-a),
          reserve-b:       (+ res-b amount-b),
          total-lp-supply: (+ total-lp lp-mint)
        })
      )
      (map-set lp-balances
        { pool-id: pool-id, holder: caller }
        { balance: (+ (get-lp-balance pool-id caller) lp-mint) }
      )
      (print { event: "add-liquidity", pool-id: pool-id, provider: caller,
               amount-a: amount-a, amount-b: amount-b, lp-mint: lp-mint })
      (ok lp-mint)
      ))
    ERR-POOL-NOT-FOUND
  ))
)

;; Burn LP shares to withdraw a proportional slice of each reserve.
(define-public (remove-liquidity
  (pool-id   uint)
  (lp-amount uint)
  (min-a     uint)
  (min-b     uint)
)
  (let (
    (caller tx-sender)
  )
  (asserts! (not (var-get contract-paused)) ERR-POOL-PAUSED)
  (asserts! (> lp-amount u0) ERR-ZERO-AMOUNT)
  (match (map-get? pools { pool-id: pool-id })
    pool
    (begin
      (asserts! (not (get paused pool)) ERR-POOL-PAUSED)
      (let (
        (total-lp  (get total-lp-supply pool))
        (res-a     (get reserve-a pool))
        (res-b     (get reserve-b pool))
        (holder-lp (get-lp-balance pool-id caller))
        (out-a     (mul-div lp-amount res-a total-lp))
        (out-b     (mul-div lp-amount res-b total-lp))
      )
      (asserts! (>= holder-lp lp-amount) ERR-INSUFFICIENT-BALANCE)
      (asserts! (>= out-a min-a)         ERR-SLIPPAGE-EXCEEDED)
      (asserts! (>= out-b min-b)         ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> out-a u0)             ERR-INSUFFICIENT-LIQUIDITY)
      (asserts! (> out-b u0)             ERR-INSUFFICIENT-LIQUIDITY)
      (map-set lp-balances
        { pool-id: pool-id, holder: caller }
        { balance: (- holder-lp lp-amount) }
      )
      (map-set pools { pool-id: pool-id }
        (merge pool {
          reserve-a:       (- res-a out-a),
          reserve-b:       (- res-b out-b),
          total-lp-supply: (- total-lp lp-amount)
        })
      )
      (print { event: "remove-liquidity", pool-id: pool-id, provider: caller,
               lp-burn: lp-amount, out-a: out-a, out-b: out-b })
      (ok { out-a: out-a, out-b: out-b })
      ))
    ERR-POOL-NOT-FOUND
  ))
)

;; ============================================================
;; SWAP
;; ============================================================

;; Exchange token-a for token-b (or vice versa) using the StableSwap invariant.
;; LP fees accrue to the pool reserves; protocol fees are tracked separately.
(define-public (swap
  (pool-id   uint)
  (a-to-b    bool)
  (amount-in uint)
  (min-out   uint)
)
  (let (
    (caller tx-sender)
  )
  (asserts! (not (var-get contract-paused)) ERR-POOL-PAUSED)
  (asserts! (> amount-in u0) ERR-ZERO-AMOUNT)
  (match (map-get? pools { pool-id: pool-id })
    pool
    (begin
      (asserts! (not (get paused pool)) ERR-POOL-PAUSED)
      (asserts! (oracle-fresh? (get oracle-key pool)) ERR-ORACLE-STALE)
      (asserts! (within-peg? (get-oracle-price (get oracle-key pool))) ERR-PEG-DEVIATION)
      (let (
        (amp       (get amplification pool))
        (fee-bps   (get swap-fee-bps pool))
        (res-a     (get reserve-a pool))
        (res-b     (get reserve-b pool))
        (gross-out (if a-to-b
                     (stableswap-out amp res-a res-b amount-in)
                     (stableswap-out amp res-b res-a amount-in)))
        (fee-info  (apply-fee gross-out fee-bps))
        (net-out   (get net-out fee-info))
        (proto-fee (get protocol-fee fee-info))
        (lp-fee    (get lp-fee fee-info))
      )
      (asserts! (>= net-out min-out) ERR-SLIPPAGE-EXCEEDED)
      (asserts! (> net-out u0)       ERR-INSUFFICIENT-LIQUIDITY)
      ;; LP fee stays in pool as reserve; only net-out + proto-fee leave
      (if a-to-b
        (begin
          (map-set pools { pool-id: pool-id }
            (merge pool {
              reserve-a: (+ res-a amount-in),
              reserve-b: (- res-b (+ net-out proto-fee))
            })
          )
          (var-set total-protocol-fees-b (+ (var-get total-protocol-fees-b) proto-fee))
          (match (map-get? pool-volumes { pool-id: pool-id })
            vol (map-set pool-volumes { pool-id: pool-id }
                  (merge vol { volume-a: (+ (get volume-a vol) amount-in),
                               fee-b:    (+ (get fee-b vol) lp-fee) }))
            true
          )
        )
        (begin
          (map-set pools { pool-id: pool-id }
            (merge pool {
              reserve-a: (- res-a (+ net-out proto-fee)),
              reserve-b: (+ res-b amount-in)
            })
          )
          (var-set total-protocol-fees-a (+ (var-get total-protocol-fees-a) proto-fee))
          (match (map-get? pool-volumes { pool-id: pool-id })
            vol (map-set pool-volumes { pool-id: pool-id }
                  (merge vol { volume-b: (+ (get volume-b vol) amount-in),
                               fee-a:    (+ (get fee-a vol) lp-fee) }))
            true
          )
        )
      )
      (print { event: "swap", pool-id: pool-id, trader: caller, a-to-b: a-to-b,
               amount-in: amount-in, net-out: net-out,
               protocol-fee: proto-fee, lp-fee: lp-fee })
      (ok net-out)
      ))
    ERR-POOL-NOT-FOUND
  ))
)

;; ============================================================
;; COLLATERAL MANAGEMENT
;; ============================================================

;; Record a collateral deposit that backs synthetic positions in a pool.
;; In a production deployment this would escrow real tokens; here we record
;; the accounting entry and emit an event.
(define-public (deposit-collateral (pool-id uint) (amount uint))
  (let (
    (caller tx-sender)
  )
  (asserts! (not (var-get contract-paused)) ERR-POOL-PAUSED)
  (asserts! (> amount u0) ERR-ZERO-AMOUNT)
  (asserts! (is-some (map-get? pools { pool-id: pool-id })) ERR-POOL-NOT-FOUND)
  (let (
    (existing (default-to u0
      (get amount (map-get? collateral-deposits { depositor: caller, pool-id: pool-id }))))
    (new-total (+ existing amount))
  )
  (map-set collateral-deposits
    { depositor: caller, pool-id: pool-id }
    { amount: new-total, last-updated: stacks-block-height }
  )
  (print { event: "collateral-deposited", pool-id: pool-id,
           depositor: caller, amount: amount, total: new-total })
  (ok true)
  ))
)

;; Withdraw collateral provided the remaining balance still satisfies the
;; pool's minimum collateral-ratio against the caller's LP exposure.
(define-public (withdraw-collateral (pool-id uint) (amount uint))
  (let (
    (caller tx-sender)
  )
  (asserts! (not (var-get contract-paused)) ERR-POOL-PAUSED)
  (asserts! (> amount u0) ERR-ZERO-AMOUNT)
  (match (map-get? collateral-deposits { depositor: caller, pool-id: pool-id })
    deposit
    (begin
      (asserts! (>= (get amount deposit) amount) ERR-INSUFFICIENT-BALANCE)
      (match (map-get? pools { pool-id: pool-id })
        pool
        (let (
          (new-collateral (- (get amount deposit) amount))
          (oracle-price   (get-oracle-price (get oracle-key pool)))
          (required-ratio (get collateral-ratio pool))
          ;; LP exposure valued in oracle price units
          (lp-held        (get-lp-balance pool-id caller))
          (exposure       (mul-div lp-held oracle-price PRECISION))
          (min-collateral (mul-div exposure required-ratio BPS-DENOMINATOR))
        )
        (asserts! (>= new-collateral min-collateral) ERR-COLLATERAL-RATIO)
        (map-set collateral-deposits
          { depositor: caller, pool-id: pool-id }
          { amount: new-collateral, last-updated: stacks-block-height }
        )
        (print { event: "collateral-withdrawn", pool-id: pool-id,
                 depositor: caller, amount: amount, remaining: new-collateral })
        (ok true)
        )
        ERR-POOL-NOT-FOUND
      )
    )
    ERR-INSUFFICIENT-BALANCE
  ))
)

;; ============================================================
;; REDEMPTION - BTC-BACKED EXIT
;; ============================================================

;; Initiate a redemption of synthetic stablecoin tokens for BTC-backed value.
;; Emits a structured event that off-chain bridge relayers listen for to settle
;; the corresponding Bitcoin-side transaction.
(define-public (initiate-redemption
  (pool-id uint)
  (amount  uint)
  (a-side  bool)   ;; true = redeem token-a, false = redeem token-b
)
  (let (
    (caller tx-sender)
  )
  (asserts! (not (var-get contract-paused))   ERR-POOL-PAUSED)
  (asserts! (not (var-get redemptions-paused)) ERR-REDEMPTION-PAUSED)
  (asserts! (> amount u0) ERR-ZERO-AMOUNT)
  (match (map-get? pools { pool-id: pool-id })
    pool
    (begin
      (asserts! (not (get paused pool)) ERR-POOL-PAUSED)
      (asserts! (oracle-fresh? (get oracle-key pool)) ERR-ORACLE-STALE)
      (asserts! (within-peg? (get-oracle-price (get oracle-key pool))) ERR-PEG-DEVIATION)
      (let (
        (oracle-price (get-oracle-price (get oracle-key pool)))
        (btc-value    (mul-div amount oracle-price PRECISION))
      )
      (print { event: "redemption-initiated", pool-id: pool-id, redeemer: caller,
               amount: amount, a-side: a-side, btc-value: btc-value,
               block-height: stacks-block-height })
      (ok btc-value)
      ))
    ERR-POOL-NOT-FOUND
  ))
)

;; ============================================================
;; ADMIN / GOVERNANCE
;; ============================================================

;; Pause or resume all contract operations.
(define-public (set-contract-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set contract-paused paused)
    (print { event: "contract-paused", paused: paused })
    (ok true)
  )
)

;; Pause or resume the redemption pathway specifically.
(define-public (set-redemptions-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set redemptions-paused paused)
    (print { event: "redemptions-paused", paused: paused })
    (ok true)
  )
)

;; Update the address that receives protocol fees.
(define-public (set-protocol-fee-address (new-address principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (var-set protocol-fee-address new-address)
    (ok true)
  )
)

;; Reset the accumulated protocol fee counters after off-chain settlement.
;; Actual token transfers are coordinated via the emitted event.
(define-public (claim-protocol-fees)
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-AUTHORIZED)
    (let (
      (fees-a (var-get total-protocol-fees-a))
      (fees-b (var-get total-protocol-fees-b))
    )
    (var-set total-protocol-fees-a u0)
    (var-set total-protocol-fees-b u0)
    (print { event: "protocol-fees-claimed", fees-a: fees-a, fees-b: fees-b,
             address: (var-get protocol-fee-address) })
    (ok { fees-a: fees-a, fees-b: fees-b })
    )
  )
)
