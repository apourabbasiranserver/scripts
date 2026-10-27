    ;                 cPanel Accounts
    ;                        │
    ;          ┌─────────────┴─────────────┐
    ;          │                           │
    ;    owner = staff              owner != staff
    ;          │                           │
    ;       NO CHANGE                      │
    ;                                      │
    ;                      ┌───────────────┴───────────────┐
    ;                      │                               │
    ;            owner is valid reseller?          invalid owner
    ;                      │                               │
    ;                    NO CHANGE                  ROOT / ORPHANED
    ;                                                      │
    ;                                                      ▼
    ;                                                    staff