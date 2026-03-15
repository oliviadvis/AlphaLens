;; AlphaLens - Trading Reputation Token
;; Scores trading behavior (win rates, drawdown patterns, execution quality)
;; into a portable, on-chain reputation token for each trader.

;; ============================================================
;; Constants
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

(define-constant ERR-NOT-OWNER             (err u100))
(define-constant ERR-NOT-AUTHORIZED        (err u101))
(define-constant ERR-ALREADY-REGISTERED   (err u102))
(define-constant ERR-NOT-REGISTERED       (err u103))
(define-constant ERR-INVALID-PARAMS       (err u104))
(define-constant ERR-TRADE-NOT-FOUND      (err u105))
(define-constant ERR-TRADE-ALREADY-CLOSED (err u106))
(define-constant ERR-ZERO-AMOUNT          (err u107))
(define-constant ERR-COOLDOWN-ACTIVE      (err u108))
(define-constant ERR-REPORTER-NOT-FOUND   (err u109))

;; Score weight factors (basis points, sum = 10000)
(define-constant WEIGHT-WIN-RATE         u4000)  ;; 40%
(define-constant WEIGHT-AVG-RETURN       u2500)  ;; 25%
(define-constant WEIGHT-DRAWDOWN         u2000)  ;; 20%
(define-constant WEIGHT-EXEC-QUALITY     u1500)  ;; 15%

;; Scoring scale: 0-10000 (represents 0.00 - 100.00)
(define-constant MAX-SCORE u10000)

;; Minimum trades required before a score is considered meaningful
(define-constant MIN-TRADES-FOR-SCORE u5)

;; Cooldown between trade submissions (in blocks, ~10 minutes)
(define-constant SUBMISSION-COOLDOWN u144)

;; Maximum drawdown percentage stored as basis points (10000 = 100%)
(define-constant MAX-DRAWDOWN-BPS u10000)

;; ============================================================
;; Data Maps and Variables
;; ============================================================

;; Tracks authorized data reporters (oracles / front-ends that submit trade data)
(define-map reporters
  { reporter: principal }
  {
    active:        bool,
    added-at:      uint,
    total-reports: uint
  }
)

;; Core trader profile
(define-map trader-profiles
  { trader: principal }
  {
    registered-at:    uint,    ;; block height of registration
    total-trades:     uint,    ;; lifetime trade count
    winning-trades:   uint,    ;; trades closed in profit
    losing-trades:    uint,    ;; trades closed at a loss
    breakeven-trades: uint,    ;; trades closed at zero PnL
    total-pnl-bps:    int,     ;; cumulative PnL in basis points (can be negative)
    peak-pnl-bps:     int,     ;; highest cumulative PnL reached
    max-drawdown-bps: uint,    ;; worst drawdown from peak, in basis points
    exec-quality-sum: uint,    ;; sum of execution quality scores (0-100 each)
    last-trade-block: uint,    ;; block of the most recent trade submission
    reputation-score: uint,    ;; composite score 0-10000
    score-updated-at: uint     ;; block height of last score recalculation
  }
)

;; Individual trade records
(define-map trades
  { trade-id: uint }
  {
    trader:       principal,
    reporter:     principal,
    asset-symbol: (string-ascii 12),
    direction:    (string-ascii 5),  ;; "long" or "short"
    entry-price:  uint,              ;; price at open (arbitrary units)
    exit-price:   uint,              ;; price at close (0 if still open)
    size-units:   uint,              ;; position size
    pnl-bps:      int,               ;; profit/loss as basis points of entry value
    exec-score:   uint,              ;; execution quality 0-100
    opened-at:    uint,              ;; block height
    closed-at:    uint,              ;; block height (0 = still open)
    is-closed:    bool
  }
)

;; Trade ID counter
(define-data-var trade-id-nonce uint u0)

;; Total registered traders
(define-data-var total-traders uint u0)

;; ============================================================
;; Private Helpers
;; ============================================================

;; Absolute value for int
(define-private (abs-int (n int))
  (if (< n 0) (* n -1) n)
)

;; Clamp a uint to [0, MAX-SCORE]
(define-private (clamp-score (raw uint))
  (if (> raw MAX-SCORE) MAX-SCORE raw)
)

;; Convert numerator/denominator to basis points (0-10000)
(define-private (ratio-to-bps (numerator uint) (denominator uint))
  (if (is-eq denominator u0)
    u0
    (/ (* numerator u10000) denominator)
  )
)

;; Win-rate component: maps win-rate (0-10000 bps) -> score contribution
(define-private (calc-win-rate-component (winning uint) (total uint))
  (if (is-eq total u0)
    u0
    (let ((win-rate-bps (ratio-to-bps winning total)))
      (/ (* win-rate-bps WEIGHT-WIN-RATE) u10000)
    )
  )
)

;; Average return component: maps avg PnL [-10000,+10000] -> score contribution
(define-private (calc-avg-return-component (total-pnl-bps int) (total-trades uint))
  (if (is-eq total-trades u0)
    u0
    (let (
      (avg-pnl    (/ total-pnl-bps (to-int total-trades)))
      ;; shift [-10000,10000] -> [0,20000], halve -> [0,10000]
      (shifted    (+ (/ total-pnl-bps (to-int total-trades)) 10000))
      (clamped    (if (< (+ (/ total-pnl-bps (to-int total-trades)) 10000) 0)
                    0
                    (+ (/ total-pnl-bps (to-int total-trades)) 10000)))
      (normalized (/ (to-uint (if (< (+ (/ total-pnl-bps (to-int total-trades)) 10000) 0)
                                0
                                (+ (/ total-pnl-bps (to-int total-trades)) 10000))) u2))
    )
      (/ (* (clamp-score normalized) WEIGHT-AVG-RETURN) u10000)
    )
  )
)

;; Drawdown component: lower drawdown = higher score (inverted)
(define-private (calc-drawdown-component (max-drawdown-bps uint))
  (let ((inverted (if (>= max-drawdown-bps MAX-DRAWDOWN-BPS)
    u0
    (- MAX-DRAWDOWN-BPS max-drawdown-bps)
  )))
    (/ (* inverted WEIGHT-DRAWDOWN) u10000)
  )
)

;; Execution quality component: avg exec 0-100, normalized to 0-10000
(define-private (calc-exec-quality-component (exec-sum uint) (total-trades uint))
  (if (is-eq total-trades u0)
    u0
    (let (
      (avg-exec   (/ exec-sum total-trades))  ;; 0-100
      (normalized (* (/ exec-sum total-trades) u100))           ;; 0-10000
    )
      (/ (* (clamp-score normalized) WEIGHT-EXEC-QUALITY) u10000)
    )
  )
)

;; Composite reputation score: 0 until MIN-TRADES-FOR-SCORE is reached
(define-private (compute-score
  (winning      uint)
  (total        uint)
  (total-pnl    int)
  (drawdown-bps uint)
  (exec-sum     uint)
)
  (if (< total MIN-TRADES-FOR-SCORE)
    u0
    (let (
      (c1 (calc-win-rate-component winning total))
      (c2 (calc-avg-return-component total-pnl total))
      (c3 (calc-drawdown-component drawdown-bps))
      (c4 (calc-exec-quality-component exec-sum total))
    )
      (clamp-score (+ c1 (+ c2 (+ c3 c4))))
    )
  )
)

;; Update max drawdown from peak given new cumulative PnL
(define-private (update-drawdown (peak int) (current-pnl int) (old-drawdown uint))
  (if (<= current-pnl peak)
    (let (
      (drop        (to-uint (abs-int (- peak current-pnl))))
      (peak-abs    (to-uint (if (< peak 0) 0 peak)))
      (new-dd-bps  (if (is-eq (to-uint (if (< peak 0) 0 peak)) u0)
        u0
        (ratio-to-bps (to-uint (abs-int (- peak current-pnl))) (to-uint (if (< peak 0) 0 peak)))
      ))
    )
      (if (> new-dd-bps old-drawdown) new-dd-bps old-drawdown)
    )
    old-drawdown
  )
)

;; ============================================================
;; Reporter Management (Contract Owner only)
;; ============================================================

(define-public (add-reporter (reporter principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (is-none (map-get? reporters { reporter: reporter })) ERR-ALREADY-REGISTERED)
    (map-set reporters
      { reporter: reporter }
      {
        active:        true,
        added-at:      stacks-block-height,
        total-reports: u0
      }
    )
    (ok true)
  )
)

(define-public (remove-reporter (reporter principal))
  (begin
    (asserts! (is-eq tx-sender CONTRACT-OWNER) ERR-NOT-OWNER)
    (asserts! (is-some (map-get? reporters { reporter: reporter })) ERR-REPORTER-NOT-FOUND)
    (map-set reporters
      { reporter: reporter }
      (merge (unwrap-panic (map-get? reporters { reporter: reporter }))
             { active: false })
    )
    (ok true)
  )
)

;; ============================================================
;; Trader Registration
;; ============================================================

(define-public (register-trader)
  (begin
    (asserts! (is-none (map-get? trader-profiles { trader: tx-sender })) ERR-ALREADY-REGISTERED)
    (map-set trader-profiles
      { trader: tx-sender }
      {
        registered-at:    stacks-block-height,
        total-trades:     u0,
        winning-trades:   u0,
        losing-trades:    u0,
        breakeven-trades: u0,
        total-pnl-bps:    0,
        peak-pnl-bps:     0,
        max-drawdown-bps: u0,
        exec-quality-sum: u0,
        last-trade-block: u0,
        reputation-score: u0,
        score-updated-at: stacks-block-height
      }
    )
    (var-set total-traders (+ (var-get total-traders) u1))
    (ok true)
  )
)

;; ============================================================
;; Trade Lifecycle (Reporters only)
;; ============================================================

;; Open a new trade record on behalf of a registered trader
(define-public (open-trade
  (trader       principal)
  (asset-symbol (string-ascii 12))
  (direction    (string-ascii 5))
  (entry-price  uint)
  (size-units   uint)
)
  (let (
    (reporter-data (map-get? reporters { reporter: tx-sender }))
    (profile       (map-get? trader-profiles { trader: trader }))
    (tid           (+ (var-get trade-id-nonce) u1))
  )
    (asserts! (is-some reporter-data) ERR-NOT-AUTHORIZED)
    (asserts! (get active (unwrap-panic reporter-data)) ERR-NOT-AUTHORIZED)
    (asserts! (is-some profile) ERR-NOT-REGISTERED)
    (asserts! (> entry-price u0) ERR-ZERO-AMOUNT)
    (asserts! (> size-units u0)  ERR-ZERO-AMOUNT)
    (asserts! (or (is-eq direction "long") (is-eq direction "short")) ERR-INVALID-PARAMS)

    (var-set trade-id-nonce tid)
    (map-set trades
      { trade-id: tid }
      {
        trader:       trader,
        reporter:     tx-sender,
        asset-symbol: asset-symbol,
        direction:    direction,
        entry-price:  entry-price,
        exit-price:   u0,
        size-units:   size-units,
        pnl-bps:      0,
        exec-score:   u0,
        opened-at:    stacks-block-height,
        closed-at:    u0,
        is-closed:    false
      }
    )
    (map-set reporters
      { reporter: tx-sender }
      (merge (unwrap-panic reporter-data)
             { total-reports: (+ (get total-reports (unwrap-panic reporter-data)) u1) })
    )
    (ok tid)
  )
)

;; Close an existing trade and recompute the trader's reputation score
(define-public (close-trade
  (trade-id   uint)
  (exit-price uint)
  (exec-score uint)   ;; execution quality: 0-100
)
  (let (
    (reporter-data (map-get? reporters { reporter: tx-sender }))
    (trade         (map-get? trades { trade-id: trade-id }))
  )
    (asserts! (is-some reporter-data) ERR-NOT-AUTHORIZED)
    (asserts! (get active (unwrap-panic reporter-data)) ERR-NOT-AUTHORIZED)
    (asserts! (is-some trade) ERR-TRADE-NOT-FOUND)
    (asserts! (not (get is-closed (unwrap-panic trade))) ERR-TRADE-ALREADY-CLOSED)
    (asserts! (> exit-price u0) ERR-ZERO-AMOUNT)
    (asserts! (<= exec-score u100) ERR-INVALID-PARAMS)

    (let (
      (t         (unwrap-panic trade))
      (trader    (get trader (unwrap-panic trade)))
      (entry     (get entry-price (unwrap-panic trade)))
      (direction (get direction (unwrap-panic trade)))
    )
      (let (
        (profile   (unwrap-panic (map-get? trader-profiles { trader: (get trader (unwrap-panic trade)) })))
      )
        (let (
          ;; PnL in basis points relative to entry price
          ;; long:  (exit - entry) / entry * 10000
          ;; short: (entry - exit) / entry * 10000
          (pnl-bps (if (is-eq direction "long")
            (if (>= exit-price entry)
              (to-int (ratio-to-bps (- exit-price entry) entry))
              (* -1 (to-int (ratio-to-bps (- entry exit-price) entry)))
            )
            (if (>= entry exit-price)
              (to-int (ratio-to-bps (- entry exit-price) entry))
              (* -1 (to-int (ratio-to-bps (- exit-price entry) entry)))
            )
          ))
        )
          (let (
            (new-total     (+ (get total-trades profile) u1))
            (new-total-pnl (+ (get total-pnl-bps profile) pnl-bps))
            (new-winning   (if (> pnl-bps 0) (+ (get winning-trades profile) u1) (get winning-trades profile)))
            (new-losing    (if (< pnl-bps 0) (+ (get losing-trades profile) u1) (get losing-trades profile)))
            (new-breakeven (if (is-eq pnl-bps 0) (+ (get breakeven-trades profile) u1) (get breakeven-trades profile)))
            (new-exec-sum  (+ (get exec-quality-sum profile) exec-score))
            (old-peak      (get peak-pnl-bps profile))
          )
            (let (
              (new-peak (if (> new-total-pnl old-peak) new-total-pnl old-peak))
            )
              (let (
                (new-drawdown (update-drawdown new-peak new-total-pnl (get max-drawdown-bps profile)))
              )
                (let (
                  (new-score (compute-score new-winning new-total new-total-pnl new-drawdown new-exec-sum))
                )
                  (map-set trades
                    { trade-id: trade-id }
                    (merge t {
                      exit-price: exit-price,
                      pnl-bps:    pnl-bps,
                      exec-score: exec-score,
                      closed-at:  stacks-block-height,
                      is-closed:  true
                    })
                  )

                  (map-set trader-profiles
                    { trader: trader }
                    (merge profile {
                      total-trades:     new-total,
                      winning-trades:   new-winning,
                      losing-trades:    new-losing,
                      breakeven-trades: new-breakeven,
                      total-pnl-bps:    new-total-pnl,
                      peak-pnl-bps:     new-peak,
                      max-drawdown-bps: new-drawdown,
                      exec-quality-sum: new-exec-sum,
                      last-trade-block: stacks-block-height,
                      reputation-score: new-score,
                      score-updated-at: stacks-block-height
                    })
                  )

                  (ok new-score)
                )
              )
            )
          )
        )
      )
    )
  )
)

;; ============================================================
;; Aggregate Historical Import (Reporter-attested)
;; Allows seeding a trader profile with off-chain historical data.
;; ============================================================

(define-public (submit-aggregate-metrics
  (trader           principal)
  (trades-count     uint)
  (wins             uint)
  (losses           uint)
  (breakevens       uint)
  (total-pnl-bps    int)
  (max-drawdown-bps uint)
  (exec-quality-avg uint)   ;; 0-100
)
  (let (
    (reporter-data (map-get? reporters { reporter: tx-sender }))
    (profile       (map-get? trader-profiles { trader: trader }))
  )
    (asserts! (is-some reporter-data) ERR-NOT-AUTHORIZED)
    (asserts! (get active (unwrap-panic reporter-data)) ERR-NOT-AUTHORIZED)
    (asserts! (is-some profile) ERR-NOT-REGISTERED)
    (asserts! (>= trades-count (+ wins (+ losses breakevens))) ERR-INVALID-PARAMS)
    (asserts! (<= max-drawdown-bps MAX-DRAWDOWN-BPS) ERR-INVALID-PARAMS)
    (asserts! (<= exec-quality-avg u100) ERR-INVALID-PARAMS)

    (let (
      (p        (unwrap-panic profile))
      (exec-sum (* exec-quality-avg trades-count))
    )
      (let (
        (new-score (compute-score wins trades-count total-pnl-bps max-drawdown-bps (* exec-quality-avg trades-count)))
      )
        (map-set trader-profiles
          { trader: trader }
          (merge p {
            total-trades:     trades-count,
            winning-trades:   wins,
            losing-trades:    losses,
            breakeven-trades: breakevens,
            total-pnl-bps:    total-pnl-bps,
            ;; conservative assumption: treat current PnL as peak for imported history
            peak-pnl-bps:     total-pnl-bps,
            max-drawdown-bps: max-drawdown-bps,
            exec-quality-sum: exec-sum,
            last-trade-block: stacks-block-height,
            reputation-score: new-score,
            score-updated-at: stacks-block-height
          })
        )
        (ok new-score)
      )
    )
  )
)

;; ============================================================
;; Read-Only Functions
;; ============================================================

;; Full trader profile
(define-read-only (get-trader-profile (trader principal))
  (map-get? trader-profiles { trader: trader })
)

;; Reputation score only
(define-read-only (get-reputation-score (trader principal))
  (match (map-get? trader-profiles { trader: trader })
    profile (some (get reputation-score profile))
    none
  )
)

;; Full trade record
(define-read-only (get-trade (trade-id uint))
  (map-get? trades { trade-id: trade-id })
)

;; Reporter details
(define-read-only (get-reporter-info (reporter principal))
  (map-get? reporters { reporter: reporter })
)

;; Active reporter check
(define-read-only (is-active-reporter (reporter principal))
  (match (map-get? reporters { reporter: reporter })
    r (get active r)
    false
  )
)

;; Total registered traders
(define-read-only (get-total-traders)
  (var-get total-traders)
)

;; Current trade ID nonce
(define-read-only (get-trade-nonce)
  (var-get trade-id-nonce)
)

;; Preview score without writing state (useful for UI previews / simulations)
(define-read-only (preview-score
  (winning          uint)
  (total            uint)
  (total-pnl-bps    int)
  (max-drawdown-bps uint)
  (exec-quality-avg uint)
)
  (compute-score winning total total-pnl-bps max-drawdown-bps (* exec-quality-avg total))
)

;; Itemized score breakdown per component for a trader
(define-read-only (get-score-breakdown (trader principal))
  (match (map-get? trader-profiles { trader: trader })
    profile
      (let (
        (total    (get total-trades profile))
        (winning  (get winning-trades profile))
        (pnl      (get total-pnl-bps profile))
        (drawdown (get max-drawdown-bps profile))
        (exec-sum (get exec-quality-sum profile))
      )
        (let (
          (c1 (calc-win-rate-component winning total))
          (c2 (calc-avg-return-component pnl total))
          (c3 (calc-drawdown-component drawdown))
          (c4 (calc-exec-quality-component exec-sum total))
        )
          (some {
            win-rate-component:     c1,
            avg-return-component:   c2,
            drawdown-component:     c3,
            exec-quality-component: c4,
            total-score:            (get reputation-score profile)
          })
        )
      )
    none
  )
)

;; Win rate in basis points (0-10000) for a trader
(define-read-only (get-win-rate-bps (trader principal))
  (match (map-get? trader-profiles { trader: trader })
    profile
      (some (ratio-to-bps (get winning-trades profile) (get total-trades profile)))
    none
  )
)

;; Average PnL per trade in basis points
(define-read-only (get-avg-pnl-bps (trader principal))
  (match (map-get? trader-profiles { trader: trader })
    profile
      (let ((total (get total-trades profile)))
        (if (is-eq total u0)
          (some 0)
          (some (/ (get total-pnl-bps profile) (to-int total)))
        )
      )
    none
  )
)
