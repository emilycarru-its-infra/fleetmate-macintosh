import ArgumentParser
import Foundation
import Rainbow
import FleetMateCore

struct StatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Get fleet status overview from the inventory (Snipe-IT or Ledgine)"
    )
    
    @Flag(name: .shortAndLong, help: "Include detailed breakdown")
    var verbose: Bool = false
    
    @Flag(name: .shortAndLong, help: "Output as JSON")
    var json: Bool = false
    
    func run() async throws {
        let config = try FleetMateConfig.load()
        
        var status = FleetStatus()
        
        // Ledgine, when it is the selected inventory: Snipe-IT is not asked.
        if !config.usesSnipeInventory {
            if config.isLedgineConfigured {
                do {
                    let counts = try await LedgineInventoryService(config: config).statusCounts()
                    status.ledgine = SnipeITStatus(
                        totalAssets: counts.total,
                        deployedAssets: counts.inUse,
                        readyToDeploy: counts.inStock,
                        archivedAssets: counts.retired,
                        locations: counts.locations,
                        connected: true
                    )
                } catch {
                    status.ledgine = SnipeITStatus(connected: false, error: error.localizedDescription)
                }
            }
        }

        // Gather Snipe-IT stats
        let snipeService = SnipeService(config: config)
        
        if snipeService.isConfigured {
            do {
                let assets = try await snipeService.getAssets()
                let locations = try await snipeService.getLocations()
                
                let deployed = assets.filter { $0.statusLabel?.statusMeta == "deployed" }.count
                let ready = assets.filter { $0.statusLabel?.statusMeta == "deployable" }.count
                let archived = assets.filter { $0.statusLabel?.statusMeta == "archived" }.count
                
                status.snipeIT = SnipeITStatus(
                    totalAssets: assets.count,
                    deployedAssets: deployed,
                    readyToDeploy: ready,
                    archivedAssets: archived,
                    locations: locations.count,
                    connected: true
                )
            } catch {
                status.snipeIT = SnipeITStatus(connected: false, error: error.localizedDescription)
            }
        }
        
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(status)
            print(String(data: data, encoding: .utf8) ?? "{}")
        } else {
            printStatus(status, verbose: verbose, ledgine: !config.usesSnipeInventory)
        }
    }
    
    private func printStatus(_ status: FleetStatus, verbose: Bool, ledgine: Bool) {
        print("\n" + "═══════════════════════════════════════════════════════".bold)
        print("                   " + "FleetMate Status".bold.green)
        print("═══════════════════════════════════════════════════════".bold + "\n")
        
        print((ledgine ? "Ledgine" : "Snipe-IT").bold.cyan)
        if let snipe = ledgine ? status.ledgine : status.snipeIT {
            if snipe.connected {
                print("   Status:".lightBlue + "        " + "Connected".green)
                print("   Total Assets:".lightBlue + "  \(snipe.totalAssets)")
                print("   Deployed:".lightBlue + "      \(snipe.deployedAssets)")
                print("   Ready:".lightBlue + "         \(snipe.readyToDeploy)")
                print("   Archived:".lightBlue + "      \(snipe.archivedAssets)")
                print("   Locations:".lightBlue + "     \(snipe.locations)")
            } else {
                print("   Status:".lightBlue + "        " + "Disconnected".red)
                if let error = snipe.error {
                    print("   Error:".lightBlue + "         \(error)")
                }
            }
        } else {
            print("   Status:".lightBlue + "        " + "Not Configured".yellow)
        }
        
        print("\n" + "═══════════════════════════════════════════════════════".bold + "\n")
    }
    
    private func formatCount(_ count: Int, warning: Int, critical: Int) -> String {
        if count >= critical {
            return "\(count)".red
        } else if count >= warning {
            return "\(count)".yellow
        } else {
            return "\(count)".green
        }
    }
}

// MARK: - Status Models

struct FleetStatus: Codable {
    var snipeIT: SnipeITStatus?
    /// Ledgine's counts, in the same shape, when it is the selected inventory.
    var ledgine: SnipeITStatus?
    var timestamp: String = ISO8601DateFormatter().string(from: Date())
}

struct SnipeITStatus: Codable {
    var totalAssets: Int = 0
    var deployedAssets: Int = 0
    var readyToDeploy: Int = 0
    var archivedAssets: Int = 0
    var locations: Int = 0
    var connected: Bool = false
    var error: String?
}
