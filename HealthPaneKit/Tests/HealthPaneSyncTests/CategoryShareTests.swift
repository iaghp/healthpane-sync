import Testing
@testable import HealthPaneSync

@Suite struct CategoryShareTests {
    @Test func sharesAddUpByCategoryLargestFirst() {
        let shares = HealthCategory.shares(of: [.stepCount: 600, .activeEnergyBurned: 150, .heartRate: 250, .sleepAnalysis: 0])
        #expect(shares.map(\.category) == [.activity, .heart])
        #expect(shares.map(\.samples) == [750, 250])
        #expect(shares.map(\.share) == [0.75, 0.25])
    }

    @Test func nothingReadMeansNoShares() {
        #expect(HealthCategory.shares(of: [:]).isEmpty)
        #expect(HealthCategory.shares(of: [.heartRate: 0]).isEmpty)
    }

    @Test func equalCountsKeepAFixedOrder() {
        let shares = HealthCategory.shares(of: [.heartRate: 10, .stepCount: 10])
        #expect(shares.map(\.category) == [.activity, .heart])
    }
}
