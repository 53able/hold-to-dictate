import Foundation

func emit(_ metric: DictationMetric, to sink: MetricsSink) {
    sink.record(metric)
}
