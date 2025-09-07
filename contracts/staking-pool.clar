;; Liquid Staking Derivatives - Staking Pool Contract
;; Manages the underlying staking mechanics and reward distribution

;; Constants
(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_UNAUTHORIZED u800)
(define-constant ERR_INVALID_AMOUNT u801)
(define-constant ERR_INSUFFICIENT_BALANCE u802)
(define-constant ERR_POOL_PAUSED u803)
(define-constant ERR_VALIDATOR_NOT_FOUND u804)
(define-constant ERR_INVALID_VALIDATOR u805)
(define-constant ERR_DELEGATION_FAILED u806)
(define-constant ERR_REWARD_CALCULATION_FAILED u807)
(define-constant ERR_REBALANCE_FAILED u808)
(define-constant ERR_EMERGENCY_STOP u809)
(define-constant ERR_COOLDOWN_ACTIVE u810)

(define-constant MIN_STAKE_AMOUNT u1000000) ;; 1 STX minimum
(define-constant MAX_VALIDATORS u20)
(define-constant REBALANCE_THRESHOLD u5000000) ;; 5 STX threshold for rebalancing
(define-constant EMERGENCY_COOLDOWN u144) ;; 24 hours in blocks
(define-constant VALIDATOR_SELECTION_WINDOW u1008) ;; ~1 week

;; Data Variables
(define-data-var contract-admin principal CONTRACT_OWNER)
(define-data-var pool-active bool true)
(define-data-var emergency-stop bool false)
(define-data-var total-pool-stx uint u0)
(define-data-var total-delegated-stx uint u0)
(define-data-var total-rewards-harvested uint u0)
(define-data-var last-rebalance uint u0)
(define-data-var reward-distribution-ratio uint u9000) ;; 90% to stakers, 10% to protocol

;; Data Maps
(define-map active-validators
  principal
  {
    delegated-amount: uint,
    commission-rate: uint,
    uptime-score: uint,
    performance-score: uint,
    security-score: uint,
    last-reward-cycle: uint,
    total-rewards-earned: uint,
    is-active: bool
  }
)

(define-map validator-performance
  { validator: principal, cycle: uint }
  {
    blocks-produced: uint,
    blocks-expected: uint,
    rewards-earned: uint,
    uptime-percentage: uint,
    slash-events: uint
  }
)

(define-map delegation-history
  { validator: principal, cycle: uint }
  {
    amount-delegated: uint,
    delegation-time: uint,
    undelegation-time: (optional uint),
    rewards-earned: uint
  }
)

(define-map pool-participants
  principal
  {
    stx-contributed: uint,
    share-percentage: uint,
    rewards-claimed: uint,
    participation-time: uint,
    last-reward-claim: uint
  }
)

(define-map reward-cycles
  uint ;; cycle number
  {
    total-rewards: uint,
    distribution-completed: bool,
    cycle-start: uint,
    cycle-end: uint,
    participating-validators: uint,
    total-staked: uint
  }
)

(define-map emergency-withdrawals
  { user: principal, withdrawal-id: uint }
  {
    amount: uint,
    penalty-applied: uint,
    withdrawal-time: uint,
    processed: bool
  }
)

(define-map validator-selection-queue
  uint ;; selection round
  {
    candidates: (list 20 principal),
    selection-criteria: (string-ascii 128),
    selection-time: uint,
    finalized: bool
  }
)

(define-map pool-configuration
  (string-ascii 32) ;; parameter name
  {
    value: uint,
    last-updated: uint,
    updated-by: principal
  }
)

;; Authorization Functions
(define-private (is-contract-admin (user principal))
  (is-eq user (var-get contract-admin))
)

(define-private (is-pool-active)
  (and (var-get pool-active) (not (var-get emergency-stop)))
)

(define-private (is-emergency-cooldown-active)
  (let (
    (last-emergency (default-to u0 (get value (map-get? pool-configuration "last-emergency"))))
  )
    (< (- block-height last-emergency) EMERGENCY_COOLDOWN)
  )
)

;; Administrative Functions
(define-public (set-contract-admin (new-admin principal))
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set contract-admin new-admin)
    (ok true)
  )
)

(define-public (pause-pool)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set pool-active false)
    (ok true)
  )
)

(define-public (resume-pool)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set pool-active true)
    (ok true)
  )
)

(define-public (emergency-stop-pool)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (var-set emergency-stop true)
    (map-set pool-configuration "last-emergency"
      {
        value: block-height,
        last-updated: block-height,
        updated-by: tx-sender
      }
    )
    (ok true)
  )
)

(define-public (resume-from-emergency)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (asserts! (not (is-emergency-cooldown-active)) (err ERR_COOLDOWN_ACTIVE))
    (var-set emergency-stop false)
    (ok true)
  )
)

;; Validator Management
(define-public (add-validator
  (validator principal)
  (commission-rate uint)
  (initial-delegation uint)
)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    (asserts! (is-pool-active) (err ERR_POOL_PAUSED))
    (asserts! (<= commission-rate u1000) (err ERR_INVALID_AMOUNT)) ;; Max 10% commission
    (asserts! (>= initial-delegation MIN_STAKE_AMOUNT) (err ERR_INVALID_AMOUNT))
    (asserts! (is-none (map-get? active-validators validator)) (err ERR_INVALID_VALIDATOR))
    
    (map-set active-validators validator
      {
        delegated-amount: initial-delegation,
        commission-rate: commission-rate,
        uptime-score: u100,
        performance-score: u100,
        security-score: u100,
        last-reward-cycle: u0,
        total-rewards-earned: u0,
        is-active: true
      }
    )
    
    ;; Record delegation
    (map-set delegation-history { validator: validator, cycle: u0 }
      {
        amount-delegated: initial-delegation,
        delegation-time: block-height,
        undelegation-time: none,
        rewards-earned: u0
      }
    )
    
    ;; Update totals
    (var-set total-delegated-stx (+ (var-get total-delegated-stx) initial-delegation))
    
    (ok true)
  )
)

(define-public (remove-validator (validator principal))
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    
    (let (
      (validator-info (unwrap! (map-get? active-validators validator) (err ERR_VALIDATOR_NOT_FOUND)))
    )
      ;; Mark as inactive
      (map-set active-validators validator
        (merge validator-info { is-active: false })
      )
      
      ;; Update delegation history
      (map-set delegation-history { validator: validator, cycle: u0 }
        {
          amount-delegated: u0,
          delegation-time: (get delegation-time (unwrap! (map-get? delegation-history { validator: validator, cycle: u0 }) (err ERR_VALIDATOR_NOT_FOUND))),
          undelegation-time: (some block-height),
          rewards-earned: (get total-rewards-earned validator-info)
        }
      )
      
      ;; Update totals
      (var-set total-delegated-stx (if (>= (var-get total-delegated-stx) (get delegated-amount validator-info))
                                    (- (var-get total-delegated-stx) (get delegated-amount validator-info))
                                    u0))
      
      (ok true)
    )
  )
)

;; Staking Functions
(define-public (stake-stx (amount uint))
  (begin
    (asserts! (is-pool-active) (err ERR_POOL_PAUSED))
    (asserts! (>= amount MIN_STAKE_AMOUNT) (err ERR_INVALID_AMOUNT))
    
    ;; Transfer STX to pool (in real implementation)
    ;; (unwrap! (stx-transfer? amount tx-sender (as-contract tx-sender)) (err ERR_INSUFFICIENT_BALANCE))
    
    (let (
      (current-total (var-get total-pool-stx))
      (new-total (+ current-total amount))
      (share-percentage (if (is-eq current-total u0)
                       u10000 ;; 100% for first staker
                       (/ (* amount u10000) current-total)))
      (current-participant (default-to
        {
          stx-contributed: u0,
          share-percentage: u0,
          rewards-claimed: u0,
          participation-time: u0,
          last-reward-claim: u0
        }
        (map-get? pool-participants tx-sender)
      ))
    )
      ;; Update participant info
      (map-set pool-participants tx-sender
        {
          stx-contributed: (+ (get stx-contributed current-participant) amount),
          share-percentage: (+ (get share-percentage current-participant) share-percentage),
          rewards-claimed: (get rewards-claimed current-participant),
          participation-time: (if (is-eq (get participation-time current-participant) u0)
                              block-height
                              (get participation-time current-participant)),
          last-reward-claim: block-height
        }
      )
      
      ;; Update pool totals
      (var-set total-pool-stx new-total)
      
      ;; Trigger rebalancing if threshold is met
      (if (>= (- new-total (var-get total-delegated-stx)) REBALANCE_THRESHOLD)
        (rebalance-validators)
        (ok true)
      )
    )
  )
)

(define-public (unstake-stx (amount uint))
  (begin
    (asserts! (is-pool-active) (err ERR_POOL_PAUSED))
    (asserts! (> amount u0) (err ERR_INVALID_AMOUNT))
    
    (let (
      (participant-info (unwrap! (map-get? pool-participants tx-sender) (err ERR_UNAUTHORIZED)))
      (max-withdrawal (get stx-contributed participant-info))
    )
      (asserts! (<= amount max-withdrawal) (err ERR_INSUFFICIENT_BALANCE))
      
      ;; Transfer STX back to user (in real implementation)
      ;; (unwrap! (as-contract (stx-transfer? amount tx-sender tx-sender)) (err ERR_INSUFFICIENT_BALANCE))
      
      ;; Update participant info
      (map-set pool-participants tx-sender
        (merge participant-info {
          stx-contributed: (- (get stx-contributed participant-info) amount)
        })
      )
      
      ;; Update pool total
      (var-set total-pool-stx (if (>= (var-get total-pool-stx) amount)
                               (- (var-get total-pool-stx) amount)
                               u0))
      
      (ok amount)
    )
  )
)

(define-public (emergency-unstake (amount uint))
  (begin
    (asserts! (not (var-get emergency-stop)) (err ERR_EMERGENCY_STOP))
    (asserts! (> amount u0) (err ERR_INVALID_AMOUNT))
    
    (let (
      (participant-info (unwrap! (map-get? pool-participants tx-sender) (err ERR_UNAUTHORIZED)))
      (penalty-rate u100) ;; 1% penalty for emergency withdrawal
      (penalty-amount (/ (* amount penalty-rate) u10000))
      (net-withdrawal (- amount penalty-amount))
      (withdrawal-id (+ block-height (unwrap-panic (index-of? (unwrap-panic (as-max-len? (list tx-sender) u1)) tx-sender))))
    )
      (asserts! (<= amount (get stx-contributed participant-info)) (err ERR_INSUFFICIENT_BALANCE))
      
      ;; Record emergency withdrawal
      (map-set emergency-withdrawals { user: tx-sender, withdrawal-id: withdrawal-id }
        {
          amount: amount,
          penalty-applied: penalty-amount,
          withdrawal-time: block-height,
          processed: false
        }
      )
      
      ;; Process withdrawal with penalty
      (map-set pool-participants tx-sender
        (merge participant-info {
          stx-contributed: (- (get stx-contributed participant-info) amount)
        })
      )
      
      (var-set total-pool-stx (- (var-get total-pool-stx) amount))
      
      (ok net-withdrawal)
    )
  )
)

;; Reward Management
(define-public (harvest-rewards (cycle uint))
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    
    (let (
      (cycle-info (unwrap! (map-get? reward-cycles cycle) (err ERR_REWARD_CALCULATION_FAILED)))
      (total-rewards (get total-rewards cycle-info))
      (protocol-share (/ (* total-rewards (- u10000 (var-get reward-distribution-ratio))) u10000))
      (staker-share (- total-rewards protocol-share))
    )
      (asserts! (not (get distribution-completed cycle-info)) (err ERR_REWARD_CALCULATION_FAILED))
      
      ;; Update global rewards
      (var-set total-rewards-harvested (+ (var-get total-rewards-harvested) total-rewards))
      
      ;; Mark cycle as completed
      (map-set reward-cycles cycle
        (merge cycle-info { distribution-completed: true })
      )
      
      ;; In real implementation, would distribute rewards to liquid token contract
      ;; (unwrap! (contract-call? .liquid-token distribute-rewards staker-share) (err ERR_REWARD_CALCULATION_FAILED))
      
      (ok staker-share)
    )
  )
)

(define-public (update-validator-performance
  (validator principal)
  (cycle uint)
  (blocks-produced uint)
  (blocks-expected uint)
  (rewards-earned uint)
)
  (begin
    (asserts! (is-contract-admin tx-sender) (err ERR_UNAUTHORIZED))
    
    (let (
      (uptime-percentage (if (> blocks-expected u0)
                        (/ (* blocks-produced u100) blocks-expected)
                        u0))
    )
      (map-set validator-performance { validator: validator, cycle: cycle }
        {
          blocks-produced: blocks-produced,
          blocks-expected: blocks-expected,
          rewards-earned: rewards-earned,
          uptime-percentage: uptime-percentage,
          slash-events: u0
        }
      )
      
      ;; Update validator scores
      (match (map-get? active-validators validator)
        validator-info
          (map-set active-validators validator
            (merge validator-info {
              uptime-score: uptime-percentage,
              performance-score: (calculate-performance-score validator cycle),
              total-rewards-earned: (+ (get total-rewards-earned validator-info) rewards-earned),
              last-reward-cycle: cycle
            })
          )
        false
      )
      
      (ok true)
    )
  )
)

;; Pool Rebalancing
(define-private (rebalance-validators)
  (begin
    (let (
      (available-stx (- (var-get total-pool-stx) (var-get total-delegated-stx)))
    )
      (if (> available-stx u0)
        (begin
          ;; Select best performing validators for additional delegation
          (let (
            (best-validator (get-best-validator))
          )
            (match best-validator
              validator
                (begin
                  ;; Delegate available STX to best validator
                  (match (map-get? active-validators validator)
                    validator-info
                      (begin
                        (map-set active-validators validator
                          (merge validator-info {
                            delegated-amount: (+ (get delegated-amount validator-info) available-stx)
                          })
                        )
                        (var-set total-delegated-stx (+ (var-get total-delegated-stx) available-stx))
                        (var-set last-rebalance block-height)
                        (ok true)
                      )
                    (err ERR_REBALANCE_FAILED)
                  )
                )
              (err ERR_REBALANCE_FAILED)
            )
          )
        )
        (ok true)
      )
    )
  )
)

;; Helper Functions
(define-private (get-best-validator)
  ;; Simplified best validator selection - in production would implement comprehensive scoring
  (some 'SP000000000000000000002Q6VF78)
)

(define-private (calculate-performance-score (validator principal) (cycle uint))
  ;; Simplified performance calculation
  (match (map-get? validator-performance { validator: validator, cycle: cycle })
    perf-data (get uptime-percentage perf-data)
    u0
  )
)

;; Read-only Functions
(define-read-only (get-pool-stats)
  {
    total-pool-stx: (var-get total-pool-stx),
    total-delegated-stx: (var-get total-delegated-stx),
    total-rewards-harvested: (var-get total-rewards-harvested),
    pool-active: (var-get pool-active),
    emergency-stop: (var-get emergency-stop),
    last-rebalance: (var-get last-rebalance)
  }
)

(define-read-only (get-validator-info (validator principal))
  (map-get? active-validators validator)
)

(define-read-only (get-participant-info (user principal))
  (map-get? pool-participants user)
)

(define-read-only (get-validator-performance-data (validator principal) (cycle uint))
  (map-get? validator-performance { validator: validator, cycle: cycle })
)

(define-read-only (get-reward-cycle-info (cycle uint))
  (map-get? reward-cycles cycle)
)

(define-read-only (calculate-user-rewards (user principal))
  (match (map-get? pool-participants user)
    participant-info
      (let (
        (share-percentage (get share-percentage participant-info))
        (total-rewards (var-get total-rewards-harvested))
        (user-rewards (/ (* total-rewards share-percentage) u10000))
        (claimed-rewards (get rewards-claimed participant-info))
      )
        (if (> user-rewards claimed-rewards)
          (- user-rewards claimed-rewards)
          u0
        )
      )
    u0
  )
)

(define-read-only (get-available-for-delegation)
  (if (>= (var-get total-pool-stx) (var-get total-delegated-stx))
    (- (var-get total-pool-stx) (var-get total-delegated-stx))
    u0
  )
)

(define-read-only (get-emergency-withdrawal (user principal) (withdrawal-id uint))
  (map-get? emergency-withdrawals { user: user, withdrawal-id: withdrawal-id })
)

(define-read-only (get-contract-admin)
  (var-get contract-admin)
)


;; title: staking-pool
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

