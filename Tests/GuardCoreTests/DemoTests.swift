import Testing
@testable import GuardCore

@Suite struct DemoTests {
    @Test(arguments: [
        (DemoGuardService.Scenario.tunnel, GuardIndicator.closed), (.closed, .closed), (.open, .open), (.off, .open), (.failed, .failed),
    ])
    func scenarios(scenario: DemoGuardService.Scenario, indicator: GuardIndicator) async throws {
        let response = try await DemoGuardService(scenario: scenario, delay: .zero).send(.status)
        #expect(GuardStatus(parsing: response.output, exitCode: try #require(response.exitCode)).indicator == indicator)
    }

    @Test func unknownScenarioThrows() async {
        await #expect(throws: GuardError.timedOut) { try await DemoGuardService(scenario: .unknown, delay: .zero).send(.status) }
    }

    @Test func offAndOnChangeOnlyDemoState() async throws {
        let demo = DemoGuardService(delay: .zero)
        func indicator() async throws -> GuardIndicator {
            let response = try await demo.send(.status)
            return GuardStatus(parsing: response.output, exitCode: response.exitCode ?? -1).indicator
        }
        #expect(try await indicator() == .closed)
        _ = try await demo.send(.off)
        #expect(try await indicator() == .open)
        _ = try await demo.send(.on)
        #expect(try await indicator() == .closed)
    }

    @Test func useChangesOnlyDemoServer() async throws {
        let demo = DemoGuardService(delay: .zero), server = try #require(ServerName("NL-FREE-12"))
        func status() async throws -> GuardStatus { GuardStatus(parsing: try await demo.send(.status).output, exitCode: 0) }
        #expect(try await status().otherServers.contains(server))
        _ = try await demo.send(.use, server: server)
        #expect(try await status().server == server)
        #expect(try await !status().otherServers.contains(server))
        #expect(try await status().indicator == .closed)
        await #expect(throws: GuardError.rejected(.badRequest)) { try await demo.send(.use, server: ServerName("XX-1")) }
    }

    @Test func textsAreMarkedAsDemo() async throws {
        let demo = DemoGuardService(delay: .zero)
        for command in [GuardCommand.journal, .diagnostics] {
            #expect(try await demo.send(command).output.hasPrefix("ДЕМО"))
        }
    }
}
