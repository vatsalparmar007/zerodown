#!/usr/bin/env bash
# Two AWS Budgets that email ALERT_EMAIL:
#   zerodown-monthly  $5/month: at 50% and 100% of actual spend, and when the month is forecast to go over
#   zerodown-daily    $0.60/day: when one day's spend goes over, i.e. something was left running.
#                     A normal 2-hour work day costs about $0.20; Jenkins left on all day costs ~$1.25.
# Override the limits with BUDGET_USD and DAILY_BUDGET_USD.
source "$(dirname "$0")/config.sh"

[[ -n "${ALERT_EMAIL:-}" ]] || die "Set ALERT_EMAIL to the address that should get billing alerts."

if aws budgets describe-budget --account-id "$ACCOUNT_ID" --budget-name "$BUDGET_NAME" >/dev/null 2>&1; then
  log "Budget exists: $BUDGET_NAME (to change it: teardown.sh --all, then run this again)"
else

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
fi

# Daily "left running" alarm. AWS updates cost data a few times a day, so this email arrives
# within hours of the day going over, not instantly.
if aws budgets describe-budget --account-id "$ACCOUNT_ID" --budget-name "$DAILY_BUDGET_NAME" >/dev/null 2>&1; then
  log "Budget exists: $DAILY_BUDGET_NAME"
else
  aws budgets create-budget --account-id "$ACCOUNT_ID" --budget "{
    \"BudgetName\": \"$DAILY_BUDGET_NAME\",
    \"BudgetLimit\": {\"Amount\": \"$DAILY_BUDGET_USD\", \"Unit\": \"USD\"},
    \"TimeUnit\": \"DAILY\",
    \"BudgetType\": \"COST\",
    \"CostTypes\": {\"IncludeCredit\": false}
  }" --notifications-with-subscribers "[
    {\"Notification\": {\"NotificationType\": \"ACTUAL\", \"ComparisonOperator\": \"GREATER_THAN\", \"Threshold\": 100, \"ThresholdType\": \"PERCENTAGE\"},
     \"Subscribers\": [{\"SubscriptionType\": \"EMAIL\", \"Address\": \"$ALERT_EMAIL\"}]}
  ]"
  log "Created budget $DAILY_BUDGET_NAME: \$$DAILY_BUDGET_USD/day, alert to $ALERT_EMAIL"
fi
