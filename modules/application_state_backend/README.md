# Application state backend

Bootstrap-owned encrypted, versioned application state storage with separate Plan, Apply and administrator access. Workload retirement preserves state history and its encryption key.

Optional `access.retirement_plan_role_arn` admits a separate retirement planner to
backend reads and locking. It does not receive the state-write exemption held by
Apply/retirement execution, or permission to delete state history.
