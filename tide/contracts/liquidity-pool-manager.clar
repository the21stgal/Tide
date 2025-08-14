;; AMM DEX - Pool-Centric Architecture
;; Version 1: Organized around pool management concepts

;; Pool Management Constants
(define-constant pool-admin tx-sender)
(define-constant error-unauthorized (err u200))
(define-constant error-pool-depleted (err u201))
(define-constant error-amount-zero (err u202))
(define-constant error-slippage-exceeded (err u203))
(define-constant error-token-mismatch (err u204))
(define-constant error-operation-failed (err u205))
(define-constant error-pool-exists (err u206))
(define-constant error-pool-missing (err u207))

;; Pool State Management
(define-data-var native-asset-pool uint u0)
(define-data-var paired-token-pool uint u0)
(define-data-var liquidity-tokens-issued uint u0)
(define-data-var pool-operational bool false)

;; Associated Token Contract
(define-data-var paired-token-address principal .token)

;; Liquidity Provider Registry
(define-map provider-shares principal uint)

;; Trading Activity Log
(define-map trade-history 
  { trade-sequence: uint }
  { 
    trader: principal,
    native-input: uint,
    token-output: uint,
    native-output: uint,
    token-input: uint,
    execution-block: uint
  }
)

(define-data-var trade-counter uint u0)

;; SIP-010 Token Interface
(define-trait fungible-token
  (
    (transfer (uint principal principal (optional (buff 34))) (response bool uint))
    (get-name () (response (string-ascii 32) uint))
    (get-symbol () (response (string-ascii 32) uint))
    (get-decimals () (response uint uint))
    (get-balance (principal) (response uint uint))
    (get-total-supply () (response uint uint))
    (get-token-uri () (response (optional (string-utf8 256)) uint))
  )
)

;; Utility Functions

;; Select smaller value
(define-private (select-minimum (x uint) (y uint))
  (if (< x y) x y))

;; Pool Information Queries

(define-read-only (query-pool-reserves)
  {
    native-reserve: (var-get native-asset-pool),
    token-reserve: (var-get paired-token-pool)
  }
)

(define-read-only (query-provider-share (provider principal))
  (default-to u0 (map-get? provider-shares provider))
)

(define-read-only (query-total-liquidity)
  (var-get liquidity-tokens-issued)
)

(define-read-only (query-pool-status)
  (var-get pool-operational)
)

(define-read-only (query-token-address)
  (var-get paired-token-address)
)

;; Trading Calculations (0.3% fee structure)
(define-read-only (calculate-swap-output (input-amount uint) (input-reserve uint) (output-reserve uint))
  (if (or (is-eq input-amount u0) (is-eq input-reserve u0) (is-eq output-reserve u0))
    u0
    (let (
      (fee-adjusted-input (* input-amount u997))
      (calculation-numerator (* fee-adjusted-input output-reserve))
      (calculation-denominator (+ (* input-reserve u1000) fee-adjusted-input))
    )
    (/ calculation-numerator calculation-denominator)))
)

(define-read-only (calculate-swap-input (output-amount uint) (input-reserve uint) (output-reserve uint))
  (if (or (is-eq output-amount u0) (is-eq input-reserve u0) (is-eq output-reserve u0))
    u0
    (let (
      (calculation-numerator (* (* input-reserve output-amount) u1000))
      (calculation-denominator (* (- output-reserve output-amount) u997))
    )
    (+ (/ calculation-numerator calculation-denominator) u1)))
)

(define-read-only (calculate-liquidity-ratio (amount-x uint) (reserve-x uint) (reserve-y uint))
  (if (is-eq reserve-x u0)
    u0
    (/ (* amount-x reserve-y) reserve-x))
)

;; Pool Operations

(define-public (establish-pool (token-interface <fungible-token>) (native-deposit uint) (token-deposit uint))
  (let (
    (initial-liquidity (select-minimum native-deposit token-deposit))
  )
    (asserts! (not (var-get pool-operational)) error-pool-exists)
    (asserts! (> native-deposit u0) error-amount-zero)
    (asserts! (> token-deposit u0) error-amount-zero)
    (asserts! (> initial-liquidity u0) error-pool-depleted)
    
    (var-set paired-token-address (contract-of token-interface))
    
    (try! (contract-call? token-interface transfer token-deposit tx-sender (as-contract tx-sender) none))
    
    (var-set native-asset-pool native-deposit)
    (var-set paired-token-pool token-deposit)
    (var-set liquidity-tokens-issued initial-liquidity)
    (var-set pool-operational true)
    
    (map-set provider-shares tx-sender initial-liquidity)
    
    (ok initial-liquidity)
  )
)

(define-public (contribute-liquidity (token-interface <fungible-token>) (native-amount uint) (token-amount uint) (minimum-liquidity uint))
  (let (
    (current-native-reserve (var-get native-asset-pool))
    (current-token-reserve (var-get paired-token-pool))
    (current-liquidity-supply (var-get liquidity-tokens-issued))
    (liquidity-minted (select-minimum 
                       (/ (* native-amount current-liquidity-supply) current-native-reserve)
                       (/ (* token-amount current-liquidity-supply) current-token-reserve)))
    (current-provider-share (query-provider-share tx-sender))
  )
    (asserts! (var-get pool-operational) error-pool-missing)
    (asserts! (is-eq (contract-of token-interface) (var-get paired-token-address)) error-token-mismatch)
    (asserts! (> native-amount u0) error-amount-zero)
    (asserts! (> token-amount u0) error-amount-zero)
    (asserts! (>= liquidity-minted minimum-liquidity) error-slippage-exceeded)
    
    (try! (contract-call? token-interface transfer token-amount tx-sender (as-contract tx-sender) none))
    
    (var-set native-asset-pool (+ current-native-reserve native-amount))
    (var-set paired-token-pool (+ current-token-reserve token-amount))
    (var-set liquidity-tokens-issued (+ current-liquidity-supply liquidity-minted))
    
    (map-set provider-shares tx-sender (+ current-provider-share liquidity-minted))
    
    (ok liquidity-minted)
  )
)

(define-public (withdraw-liquidity (token-interface <fungible-token>) (liquidity-amount uint) (min-native uint) (min-tokens uint))
  (let (
    (current-native-reserve (var-get native-asset-pool))
    (current-token-reserve (var-get paired-token-pool))
    (current-liquidity-supply (var-get liquidity-tokens-issued))
    (current-provider-share (query-provider-share tx-sender))
    (native-withdrawal (/ (* liquidity-amount current-native-reserve) current-liquidity-supply))
    (token-withdrawal (/ (* liquidity-amount current-token-reserve) current-liquidity-supply))
  )
    (asserts! (var-get pool-operational) error-pool-missing)
    (asserts! (is-eq (contract-of token-interface) (var-get paired-token-address)) error-token-mismatch)
    (asserts! (> liquidity-amount u0) error-amount-zero)
    (asserts! (>= current-provider-share liquidity-amount) error-pool-depleted)
    (asserts! (>= native-withdrawal min-native) error-slippage-exceeded)
    (asserts! (>= token-withdrawal min-tokens) error-slippage-exceeded)
    
    (var-set native-asset-pool (- current-native-reserve native-withdrawal))
    (var-set paired-token-pool (- current-token-reserve token-withdrawal))
    (var-set liquidity-tokens-issued (- current-liquidity-supply liquidity-amount))
    
    (map-set provider-shares tx-sender (- current-provider-share liquidity-amount))
    
    (try! (as-contract (stx-transfer? native-withdrawal tx-sender tx-sender)))
    (try! (as-contract (contract-call? token-interface transfer token-withdrawal tx-sender tx-sender none)))
    
    (ok { native: native-withdrawal, tokens: token-withdrawal })
  )
)

(define-public (execute-native-to-token-swap (token-interface <fungible-token>) (native-input uint) (minimum-tokens uint))
  (let (
    (current-native-reserve (var-get native-asset-pool))
    (current-token-reserve (var-get paired-token-pool))
    (token-output (calculate-swap-output native-input current-native-reserve current-token-reserve))
    (trade-id (var-get trade-counter))
  )
    (asserts! (var-get pool-operational) error-pool-missing)
    (asserts! (is-eq (contract-of token-interface) (var-get paired-token-address)) error-token-mismatch)
    (asserts! (> native-input u0) error-amount-zero)
    (asserts! (>= token-output minimum-tokens) error-slippage-exceeded)
    (asserts! (< token-output current-token-reserve) error-pool-depleted)
    
    (var-set native-asset-pool (+ current-native-reserve native-input))
    (var-set paired-token-pool (- current-token-reserve token-output))
    
    (try! (as-contract (contract-call? token-interface transfer token-output tx-sender tx-sender none)))
    
    (map-set trade-history 
      { trade-sequence: trade-id }
      { 
        trader: tx-sender,
        native-input: native-input,
        token-output: token-output,
        native-output: u0,
        token-input: u0,
        execution-block: block-height
      }
    )
    (var-set trade-counter (+ trade-id u1))
    
    (ok token-output)
  )
)

(define-public (execute-token-to-native-swap (token-interface <fungible-token>) (token-input uint) (minimum-native uint))
  (let (
    (current-native-reserve (var-get native-asset-pool))
    (current-token-reserve (var-get paired-token-pool))
    (native-output (calculate-swap-output token-input current-token-reserve current-native-reserve))
    (trade-id (var-get trade-counter))
  )
    (asserts! (var-get pool-operational) error-pool-missing)
    (asserts! (is-eq (contract-of token-interface) (var-get paired-token-address)) error-token-mismatch)
    (asserts! (> token-input u0) error-amount-zero)
    (asserts! (>= native-output minimum-native) error-slippage-exceeded)
    (asserts! (< native-output current-native-reserve) error-pool-depleted)
    
    (try! (contract-call? token-interface transfer token-input tx-sender (as-contract tx-sender) none))
    
    (var-set native-asset-pool (- current-native-reserve native-output))
    (var-set paired-token-pool (+ current-token-reserve token-input))
    
    (try! (as-contract (stx-transfer? native-output tx-sender tx-sender)))
    
    (map-set trade-history 
      { trade-sequence: trade-id }
      { 
        trader: tx-sender,
        native-input: u0,
        token-output: u0,
        native-output: native-output,
        token-input: token-input,
        execution-block: block-height
      }
    )
    (var-set trade-counter (+ trade-id u1))
    
    (ok native-output)
  )
)