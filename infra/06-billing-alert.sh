#!/usr/bin/env bash
# Monthly AWS Budget that emails ALERT_EMAIL at 50% and 100% of actual spend, and when
# AWS forecasts the month will go over. Default limit: $5 (override with BUDGET_USD).
source "$(dirname "$0")/config.sh"

[[ -n "${ALERT_EMAIL:-}" ]] || die "Set ALERT_EMAIL to the address that should get billing alerts."

if aws budgets describe-budget --account-id "$ACCOUNT_ID" --budget-name "$BUDGET_NAME" >/dev/null 2>&1; then
  log "Budget exists: $BUDGET_NAME (to change it: teardown.sh --all, then run this again)"
  exit 0
fi

# IncludeCredit=false: alert on real usage even while free-tier credits are paying for it,
# so credits can't drain silently.
aws budgets create-budget --account-id "$ACCOUNT_ID" --budget "{
  \"BudgetName\": \"$BUDGET_NAME\",
  \"BudgetLimit\": {\"Amount\": \"$BUDGET_USD\", \"Unit\": \"USD\"},
  \"TimeUnit\": \"MONTHLY\",
  \"BudgetType\": \"COST\",
  \"CostTypes\": {\"IncludeCredit\": false}
}" --notifications-with-subscribers "[
  {\"Notification\": {\"NotificationType\": \"ACTUAL\", \"ComparisonOperator\": \"GREATER_THAN\", \"Threshold\": 50, \"ThresholdType\": \"PERCENTAGE\"},
   \"Subscribers\": [{\"SubscriptionType\": \"EMAIL\", \"Address\": \"$ALERT_EMAIL\"}]},
  {\"Notification\": {\"NotificationType\": \"ACTUAL\", \"ComparisonOperator\": \"GREATER_THAN\", \"Threshold\": 100, \"ThresholdType\": \"PERCENTAGE\"},
   \"Subscribers\": [{\"SubscriptionType\": \"EMAIL\", \"Address\": \"$ALERT_EMAIL\"}]},
  {\"Notification\": {\"NotificationType\": \"FORECASTED\", \"ComparisonOperator\": \"GREATER_THAN\", \"Threshold\": 100, \"ThresholdType\": \"PERCENTAGE\"},
   \"Subscribers\": [{\"SubscriptionType\": \"EMAIL\", \"Address\": \"$ALERT_EMAIL\"}]}
]"
log "Created budget $BUDGET_NAME: \$$BUDGET_USD/month, alerts to $ALERT_EMAIL"
