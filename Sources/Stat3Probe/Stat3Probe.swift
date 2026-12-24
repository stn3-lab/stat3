import Darwin
import Foundation
import Stat3Model
import Stat3Sources

@main
struct Stat3Probe {
    static func main() async {
        let source = LocalSystemSource(resource: "probe", interval: 1)

        do {
            try await source.start()
        } catch {
            FileHandle.standardError.write(Data("could not start the local source: \(error)\n".utf8))
            exit(1)
        }

        var batches = 0
        for await batch in source.batches {
            batches += 1
            print("batch \(batches): \(batch.samples.count) samples, \(batch.descriptors.count) descriptors")

            let orderedSamples = batch.samples
                .map { (sample: $0, attributes: formatAttributes($0.series.attributes)) }
                .sorted {
                    ($0.sample.series.metric.name.rawValue, $0.attributes)
                        < ($1.sample.series.metric.name.rawValue, $1.attributes)
                }

            for (sample, attributes) in orderedSamples {
                let rawLabel = attributes.isEmpty
                    ? sample.series.metric.name.rawValue
                    : "\(sample.series.metric.name.rawValue) \(attributes)"
                let label = rawLabel.count < 36
                    ? rawLabel.padding(toLength: 36, withPad: " ", startingAt: 0)
                    : rawLabel
                switch sample.value {
                case .scalar(let value):
                    print("  \(label) \(String(format: "%.4f", value))")
                case .distribution(let count, let sum):
                    print("  \(label) count=\(count) sum=\(sum)")
                }
            }

            for (identity, reason) in batch.unavailable.sorted(by: {
                $0.key.name.rawValue < $1.key.name.rawValue
            }) {
                print("  unavailable \(identity.name.rawValue): \(reason)")
            }

            if let details = batch.details {
                printDetails(details)
            }

            if batches >= 5 { break }
        }

        await source.stop()
    }

    private static func formatAttributes(_ attributes: MetricAttributes) -> String {
        guard !attributes.isEmpty else { return "" }
        let pairs = attributes.values.keys.sorted().map { "\($0)=\(attributes.values[$0] ?? "")" }
        return "{\(pairs.joined(separator: ", "))}"
    }

    private static func printDetails(_ details: SourceDetails) {
        if let network = details.network {
            let location = network.location ?? "—"
            print("  details.network: \(network.connected.count)/\(network.interfaces.count) connected, location=\(location)")
        }
        if let volumeClasses = details.volumeClasses {
            let summary = volumeClasses.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value.rawValue)" }
                .joined(separator: ", ")
            print("  details.volumeClasses: \(summary.isEmpty ? "none" : summary)")
        }
        if let volumeActivity = details.volumeActivity {
            print("  details.volumeActivity: \(volumeActivity.count) active")
        }
        if let totalsCapability = details.diskByteTotals {
            if let totals = totalsCapability {
                print("  details.diskByteTotals: read=\(totals.read) write=\(totals.write)")
            } else {
                print("  details.diskByteTotals: none")
            }
        }
        if let batteryCapability = details.battery {
            if let battery = batteryCapability {
                let pct = battery.percent.map { "\($0)%" } ?? "—"
                let watts = battery.watts.map { String(format: "%.2fW", $0) } ?? "—"
                print("  details.battery: \(pct) \(battery.state.rawValue) \(watts)")
            } else {
                print("  details.battery: none")
            }
        }
    }
}
