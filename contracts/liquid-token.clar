;; Liquid Staking Derivatives - Liquid Token Contract
;; Issues liquid staking derivatives (stSTX) that represent staked STX

;; Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_UNAUTHORIZED u700)
(define-constant ERR_INSUFFICIENT_BALANCE u701)
(define-constant ERR_INVALID_AMOUNT u702)
(define-constant ERR_TRANSFER_FAILED u703)
(define-constant ERR_MINT_FAILED u704)
(define-constant ERR_BURN_FAILED u705)
(define-constant ERR_PAUSED u706)
(define-constant ERR_INVALID_RECIPIENT u707)
(define-constant ERR_EXCHANGE_RATE_ERROR u708)
(define-constant ERR_SLIPPAGE_TOO_HIGH u709)

(define-constant TOKEN_NAME "Liquid Staked STX")
(define-constant TOKEN_SYMBOL "stSTX")
(define-constant TOKEN_DECIMALS u6)
(define-constant INITIAL_EXCHANGE_RATE u1000000) ;; 1:1 initially (1 STX = 1 stSTX)
(define-constant MIN_EXCHANGE_RATE u900000) ;; Minimum 0.9 STX per stSTX
(define-constant MAX_EXCHANGE_RATE u2000000) ;; Maximum 2 STX per stSTX

;; SIP-010 Token Implementation

;; Data Variables
(define-data-var contract-admin principal CONTRACT_OWNER)
(define-data-var token-paused bool false)
(define-data-var exchange-rate uint INITIAL_EXCHANGE_RATE)
(define-data-var last-exchange-rate-update uint u0)
(define-data-var total-stx-staked uint u0)
(define-data-var total-rewards-earned uint u0)
(define-data-var protocol-fee-rate uint u50) ;; 0.5% in basis points
(define-data-var accumulated-fees uint u0)

;; Fungible Token Definition
(define-fungible-token ststx)

;; Data Maps
(define-map user-stakes
  principal
  {
    staked-amount: uint,
    ststx-balance: uint,
    stake-time: uint,
    last-claim: uint,
    accumulated-rewards: uint
  }
)

(define-map exchange-rate-history
  uint ;; block-height
  {
    rate: uint,
    total-stx: uint,
    total-ststx: uint,
    timestamp: uint
  }
)

(define-map transfer-restrictions
  principal
  {
    restricted: bool,
    reason: (string-ascii 128),
    expires-at: (optional uint)
  }
)

(define-map delegation-info
  principal
  {
    delegated-to: (optional principal),
    delegation-amount: uint,
    delegation-time: uint
  }
)

(define-map reward-multipliers
  principal
  {
    multiplier: uint,
    expires-at: uint,
    reason: (string-ascii 64)
  }
)

(define-map liquidity-provider-rewards
  principal
  {
    provided-liquidity: uint,
    reward-rate: uint,
    last-update: uint,
    accumulated-rewards: uint
  }
)

;; Authorization Functions
(define-private (is-contract-admin (user principal))
  (is-eq user (var-get contract-admin))
)

(define-private (is-authorized-caller (user principal))
  (is-contract-admin user)
)

(define-private (is-token-paused)
  (var-get token-paused)
)

;; Administrative Functions
(define-public (set-contract-admin (new-admin principal))
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set contract-admin new-admin)
    (ok true)
  )
)

(define-public (pause-token)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set token-paused true)
    (ok true)
  )
)

(define-public (unpause-token)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set token-paused false)
    (ok true)
  )
)

(define-public (set-protocol-fee-rate (new-rate uint))
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (asserts! (<= new-rate u1000) (err ERR_INVALID_AMOUNT)) ;; Max 10%
    (var-set protocol-fee-rate new-rate)
    (ok true)
  )
)

;; Exchange Rate Management
(define-public (update-exchange-rate (new-total-stx uint) (new-total-rewards uint))
  (begin
    (asserts! (is-authorized-caller tx-sender) (err ERR_UNAUTHORIZED))
    (asserts! (not (is-token-paused)) (err ERR_PAUSED))
    
    (let (
      (current-ststx-supply (ft-get-supply ststx))
      (new-rate (if (is-eq current-ststx-supply u0)
                  INITIAL_EXCHANGE_RATE
                  (/ (* (+ new-total-stx new-total-rewards) u1000000) current-ststx-supply)))
    )
      (asserts! (and (>= new-rate MIN_EXCHANGE_RATE) (<= new-rate MAX_EXCHANGE_RATE)) (err ERR_EXCHANGE_RATE_ERROR))
      
      ;; Update global state
      (var-set exchange-rate new-rate)
      (var-set total-stx-staked new-total-stx)
      (var-set total-rewards-earned new-total-rewards)
      (var-set last-exchange-rate-update block-height)
      
      ;; Store rate history
      (map-set exchange-rate-history block-height
        {
          rate: new-rate,
          total-stx: new-total-stx,
          total-ststx: current-ststx-supply,
          timestamp: block-height
        }
      )
      
      (ok new-rate)
    )
  )
)

;; Core Token Functions (SIP-010)
(define-public (transfer (amount uint) (sender principal) (recipient principal) (memo (optional (buff 34))))
  (begin
    (asserts! (is-eq sender tx-sender) (err ERR_UNAUTHORIZED))
    (asserts! (not (is-token-paused)) (err ERR_PAUSED))
    (asserts! (> amount u0) (err ERR_INVALID_AMOUNT))
    (asserts! (not (is-eq sender recipient)) (err ERR_INVALID_RECIPIENT))
    (asserts! (not (is-transfer-restricted sender)) (err ERR_TRANSFER_FAILED))
    
    (ft-transfer? ststx amount sender recipient)
  )
)

(define-read-only (get-name)
  (ok TOKEN_NAME)
)

(define-read-only (get-symbol)
  (ok TOKEN_SYMBOL)
)

(define-read-only (get-decimals)
  (ok TOKEN_DECIMALS)
)

(define-read-only (get-balance (user principal))
  (ok (ft-get-balance ststx user))
)

(define-read-only (get-total-supply)
  (ok (ft-get-supply ststx))
)

(define-read-only (get-token-uri)
  (ok (some "https://liquid-staking.stacks.org/token-metadata.json"))
)

;; Staking Functions
(define-public (stake-stx (stx-amount uint))
  (begin
    (asserts! (not (is-token-paused)) (err ERR_PAUSED))
    (asserts! (> stx-amount u0) (err ERR_INVALID_AMOUNT))
    
    (let (
      (current-rate (var-get exchange-rate))
      (ststx-to-mint (/ (* stx-amount u1000000) current-rate))
      (fee-amount (calculate-protocol-fee stx-amount))
      (net-stx-amount (- stx-amount fee-amount))
      (current-stake (default-to
        { staked-amount: u0, ststx-balance: u0, stake-time: u0, last-claim: u0, accumulated-rewards: u0 }
        (map-get? user-stakes tx-sender)
      ))
    )
      ;; Transfer STX to contract (in real implementation)
      ;; (unwrap! (stx-transfer? stx-amount tx-sender (as-contract tx-sender)) (err ERR_TRANSFER_FAILED))
      
      ;; Mint stSTX tokens
      (try! (ft-mint? ststx ststx-to-mint tx-sender))
      
      ;; Update user stake info
      (map-set user-stakes tx-sender
        {
          staked-amount: (+ (get staked-amount current-stake) net-stx-amount),
          ststx-balance: (+ (get ststx-balance current-stake) ststx-to-mint),
          stake-time: block-height,
          last-claim: block-height,
          accumulated-rewards: (get accumulated-rewards current-stake)
        }
      )
      
      ;; Update global counters
      (var-set total-stx-staked (+ (var-get total-stx-staked) net-stx-amount))
      (var-set accumulated-fees (+ (var-get accumulated-fees) fee-amount))
      
      (ok ststx-to-mint)
    )
  )
)

(define-public (unstake-ststx (ststx-amount uint) (min-stx-out uint))
  (begin
    (asserts! (not (is-token-paused)) (err ERR_PAUSED))
    (asserts! (> ststx-amount u0) (err ERR_INVALID_AMOUNT))
    (asserts! (>= (ft-get-balance ststx tx-sender) ststx-amount) (err ERR_INSUFFICIENT_BALANCE))
    
    (let (
      (current-rate (var-get exchange-rate))
      (stx-to-return (/ (* ststx-amount current-rate) u1000000))
      (fee-amount (calculate-protocol-fee stx-to-return))
      (net-stx-return (- stx-to-return fee-amount))
    )
      (asserts! (>= net-stx-return min-stx-out) (err ERR_SLIPPAGE_TOO_HIGH))
      
      ;; Burn stSTX tokens
      (try! (ft-burn? ststx ststx-amount tx-sender))
      
      ;; Transfer STX back to user (in real implementation)
      ;; (unwrap! (as-contract (stx-transfer? net-stx-return tx-sender tx-sender)) (err ERR_TRANSFER_FAILED))
      
      ;; Update user stake info
      (match (map-get? user-stakes tx-sender)
        current-stake 
          (map-set user-stakes tx-sender
            (merge current-stake {
              staked-amount: (if (>= (get staked-amount current-stake) stx-to-return)
                            (- (get staked-amount current-stake) stx-to-return)
                            u0),
              ststx-balance: (if (>= (get ststx-balance current-stake) ststx-amount)
                            (- (get ststx-balance current-stake) ststx-amount)
                            u0)
            })
          )
        false ;; No existing stake found
      )
      
      ;; Update global counters
      (var-set total-stx-staked (if (>= (var-get total-stx-staked) stx-to-return)
                                 (- (var-get total-stx-staked) stx-to-return)
                                 u0))
      (var-set accumulated-fees (+ (var-get accumulated-fees) fee-amount))
      
      (ok net-stx-return)
    )
  )
)

;; Reward Distribution
(define-public (distribute-rewards (total-reward uint))
  (begin
    (asserts! (is-authorized-caller tx-sender) (err ERR_UNAUTHORIZED))
    (asserts! (> total-reward u0) (err ERR_INVALID_AMOUNT))
    
    (let (
      (protocol-fee (calculate-protocol-fee total-reward))
      (net-reward (- total-reward protocol-fee))
      (current-total-rewards (var-get total-rewards-earned))
    )
      ;; Update total rewards
      (var-set total-rewards-earned (+ current-total-rewards net-reward))
      (var-set accumulated-fees (+ (var-get accumulated-fees) protocol-fee))
      
      ;; Update exchange rate with new rewards
      (update-exchange-rate (var-get total-stx-staked) (+ current-total-rewards net-reward))
    )
  )
)

(define-public (claim-rewards)
  (let (
    (user-stake (unwrap! (map-get? user-stakes tx-sender) (err ERR_UNAUTHORIZED)))
    (current-rate (var-get exchange-rate))
    (ststx-balance (get ststx-balance user-stake))
    (current-value (/ (* ststx-balance current-rate) u1000000))
    (original-stake (get staked-amount user-stake))
    (reward-amount (if (> current-value original-stake)
                    (- current-value original-stake)
                    u0))
  )
    (asserts! (> reward-amount u0) (err ERR_INVALID_AMOUNT))
    
    ;; Update user's last claim
    (map-set user-stakes tx-sender
      (merge user-stake {
        last-claim: block-height,
        accumulated-rewards: (+ (get accumulated-rewards user-stake) reward-amount)
      })
    )
    
    ;; In real implementation, would transfer reward tokens or STX
    (ok reward-amount)
  )
)

;; Helper Functions
(define-private (calculate-protocol-fee (amount uint))
  (/ (* amount (var-get protocol-fee-rate)) u10000)
)

(define-private (is-transfer-restricted (user principal))
  (match (map-get? transfer-restrictions user)
    restriction-info
      (and (get restricted restriction-info)
           (match (get expires-at restriction-info)
             expiry (< block-height expiry)
             true))
    false
  )
)

;; Liquidity Provision Functions
(define-public (add-liquidity-rewards (user principal) (amount uint) (reward-rate uint))
  (begin
    (asserts! (is-authorized-caller tx-sender) (err ERR_UNAUTHORIZED))
    
    (map-set liquidity-provider-rewards user
      {
        provided-liquidity: amount,
        reward-rate: reward-rate,
        last-update: block-height,
        accumulated-rewards: u0
      }
    )
    (ok true)
  )
)

;; Transfer Restrictions
(define-public (restrict-transfer (user principal) (reason (string-ascii 128)) (expires-at (optional uint)))
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    
    (map-set transfer-restrictions user
      {
        restricted: true,
        reason: reason,
        expires-at: expires-at
      }
    )
    (ok true)
  )
)

(define-public (remove-transfer-restriction (user principal))
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (map-delete transfer-restrictions user)
    (ok true)
  )
)

;; Read-only Functions
(define-read-only (get-exchange-rate)
  (var-get exchange-rate)
)

(define-read-only (get-user-stake (user principal))
  (map-get? user-stakes user)
)

(define-read-only (get-protocol-stats)
  {
    total-stx-staked: (var-get total-stx-staked),
    total-rewards-earned: (var-get total-rewards-earned),
    total-ststx-supply: (ft-get-supply ststx),
    exchange-rate: (var-get exchange-rate),
    protocol-fee-rate: (var-get protocol-fee-rate),
    accumulated-fees: (var-get accumulated-fees),
    token-paused: (var-get token-paused)
  }
)

(define-read-only (get-exchange-rate-history (height uint))
  (map-get? exchange-rate-history height)
)

(define-read-only (calculate-ststx-for-stx (stx-amount uint))
  (/ (* stx-amount u1000000) (var-get exchange-rate))
)

(define-read-only (calculate-stx-for-ststx (ststx-amount uint))
  (/ (* ststx-amount (var-get exchange-rate)) u1000000)
)

(define-read-only (get-user-rewards (user principal))
  (match (map-get? user-stakes user)
    user-stake
      (let (
        (current-rate (var-get exchange-rate))
        (ststx-balance (get ststx-balance user-stake))
        (current-value (/ (* ststx-balance current-rate) u1000000))
        (original-stake (get staked-amount user-stake))
      )
        (if (> current-value original-stake)
          (- current-value original-stake)
          u0
        )
      )
    u0
  )
)

(define-read-only (is-user-restricted (user principal))
  (is-transfer-restricted user)
)

(define-read-only (get-contract-admin)
  (var-get contract-admin)
)


;; title: liquid-token
;; version:
;; summary:
;; description:

;; traits
;;

;; token definitions
;;

;; constants
;;

;; data vars
;;

;; data maps
;;

;; public functions
;;

;; read only functions
;;

;; private functions
;;

