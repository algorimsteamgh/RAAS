# Worker autoscaling on SQS queue depth (one message per uploaded CV).
# One worker processes about 600 CVs an hour. The service keeps
# worker_desired_count tasks and adds tasks while a backlog waits, up to
# worker_max_tasks. Each task applies BEDROCK_MAX_RPM on its own, so keep
# worker_max_tasks x BEDROCK_MAX_RPM within the account's Bedrock quota.
locals {
  worker_scaling = local.has_image && var.worker_max_tasks > var.worker_desired_count
}

resource "aws_appautoscaling_target" "worker" {
  count              = local.worker_scaling ? 1 : 0
  service_namespace  = "ecs"
  resource_id        = "service/${aws_ecs_cluster.main.name}/${aws_ecs_service.worker.name}"
  scalable_dimension = "ecs:service:DesiredCount"
  min_capacity       = var.worker_desired_count
  max_capacity       = var.worker_max_tasks
}

resource "aws_appautoscaling_policy" "worker_out" {
  count              = local.worker_scaling ? 1 : 0
  name               = "queue-backlog-out"
  policy_type        = "StepScaling"
  service_namespace  = aws_appautoscaling_target.worker[0].service_namespace
  resource_id        = aws_appautoscaling_target.worker[0].resource_id
  scalable_dimension = aws_appautoscaling_target.worker[0].scalable_dimension

  step_scaling_policy_configuration {
    adjustment_type         = "ChangeInCapacity"
    cooldown                = 300
    metric_aggregation_type = "Maximum"

    # Alarm threshold is worker_scale_out_backlog; bounds are relative to it.
    step_adjustment {
      metric_interval_lower_bound = 0
      metric_interval_upper_bound = var.worker_scale_out_backlog * 4
      scaling_adjustment          = 1
    }
    step_adjustment {
      metric_interval_lower_bound = var.worker_scale_out_backlog * 4
      scaling_adjustment          = 2
    }
  }
}

resource "aws_appautoscaling_policy" "worker_in" {
  count              = local.worker_scaling ? 1 : 0
  name               = "queue-empty-in"
  policy_type        = "StepScaling"
  service_namespace  = aws_appautoscaling_target.worker[0].service_namespace
  resource_id        = aws_appautoscaling_target.worker[0].resource_id
  scalable_dimension = aws_appautoscaling_target.worker[0].scalable_dimension

  step_scaling_policy_configuration {
    adjustment_type         = "ChangeInCapacity"
    cooldown                = 300
    metric_aggregation_type = "Maximum"

    step_adjustment {
      metric_interval_upper_bound = 0
      scaling_adjustment          = -1
    }
  }
}

resource "aws_cloudwatch_metric_alarm" "worker_backlog_high" {
  count               = local.worker_scaling ? 1 : 0
  alarm_name          = "${local.name}-worker-backlog-high"
  alarm_description   = "CV queue backlog: add worker tasks"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.batch.name }
  statistic           = "Maximum"
  period              = 60
  evaluation_periods  = 2
  threshold           = var.worker_scale_out_backlog
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching"
  alarm_actions       = [aws_appautoscaling_policy.worker_out[0].arn]
}

resource "aws_cloudwatch_metric_alarm" "worker_backlog_empty" {
  count               = local.worker_scaling ? 1 : 0
  alarm_name          = "${local.name}-worker-backlog-empty"
  alarm_description   = "CV queue empty for 15 minutes: remove extra worker tasks"
  namespace           = "AWS/SQS"
  metric_name         = "ApproximateNumberOfMessagesVisible"
  dimensions          = { QueueName = aws_sqs_queue.batch.name }
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 3
  threshold           = 1
  comparison_operator = "LessThanThreshold"
  treat_missing_data  = "breaching"
  alarm_actions       = [aws_appautoscaling_policy.worker_in[0].arn]
}
