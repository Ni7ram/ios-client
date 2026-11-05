//
//  SplitSdkUpdateVirtualClockTest.swift
//  SplitTests
//
//  Same scenarios as SplitSdkUpdatePollingTest, driven by a VirtualClock
//  instead of real timers and delays.
//

import XCTest
@testable import Split

class SplitSdkUpdateVirtualClockTest: XCTestCase {

    private let kChangeNbInterval: Int64 = 86400
    private let kRefreshRate = 2
    private let kNeverRefreshRate = 99999
    private let serverUrl = "localhost"
    private let kMatchingKey = IntegrationHelper.dummyUserKey

    private var clock: VirtualClock!
    private var httpClient: HttpClient!
    private var factory: SplitFactory?
    private var reqChangesIndex = 0

    override func setUp() {
        clock = VirtualClock()
        reqChangesIndex = 0
        let reqManager = HttpRequestManagerTestDispatcher(dispatcher: buildTestDispatcher(),
                                                          streamingHandler: buildStreamingHandler())
        httpClient = DefaultHttpClient(session: HttpSessionMock(), requestManager: reqManager)
    }

    func testSdkReadyOnly() throws {
        let sdkReady = XCTestExpectation(description: "SDK READY Expectation")
        let sdkUpdate = XCTestExpectation(description: "SDK Update Expectation")
        sdkUpdate.isInverted = true

        let client = buildClient(refreshRate: kNeverRefreshRate)
        client.on(event: .sdkReady) {
            sdkReady.fulfill()
        }
        client.on(event: .sdkUpdated) {
            sdkUpdate.fulfill()
        }

        wait(for: [sdkReady], timeout: 30)
        XCTAssertTrue(clock.waitForArmedTimers(intervals: [kNeverRefreshRate, kNeverRefreshRate], timeout: 5))

        clock.advance(by: kNeverRefreshRate - 1)

        // There is no signal for "nothing happened". This short real wait
        // lets any wrongly triggered update reach the handler.
        wait(for: [sdkUpdate], timeout: 0.1)

        destroy(client)
    }

    func testSdkUpdateSplits() throws {
        try assertSdkUpdatedOnRefresh()
    }

    func testSdkUpdateMySegments() throws {
        try assertSdkUpdatedOnRefresh()
    }

    private func assertSdkUpdatedOnRefresh() throws {
        let sdkReady = XCTestExpectation(description: "SDK READY Expectation")
        let sdkUpdate = XCTestExpectation(description: "SDK Update Expectation")

        let client = buildClient(refreshRate: kRefreshRate)
        client.on(event: .sdkReady) {
            sdkReady.fulfill()
        }
        client.on(event: .sdkUpdated) {
            sdkUpdate.fulfill()
        }

        wait(for: [sdkReady], timeout: 30)
        XCTAssertTrue(clock.waitForArmedTimers(intervals: [kRefreshRate, kRefreshRate], timeout: 5))

        clock.advance(by: kRefreshRate)

        wait(for: [sdkUpdate], timeout: 10)

        destroy(client)
    }

    private func buildClient(refreshRate: Int) -> SplitClient {
        let splitConfig = SplitClientConfig()
        splitConfig.segmentsRefreshRate = refreshRate
        splitConfig.featuresRefreshRate = refreshRate
        splitConfig.impressionRefreshRate = kNeverRefreshRate
        splitConfig.sdkReadyTimeOut = 60000
        splitConfig.trafficType = "client"
        splitConfig.streamingEnabled = false
        splitConfig.serviceEndpoints = ServiceEndpoints.builder()
            .set(sdkEndpoint: serverUrl).set(eventsEndpoint: serverUrl).build()

        let builder = DefaultSplitFactoryBuilder()
        _ = builder.setTestDatabase(TestingHelper.createTestDatabase(name: "SplitChangesTest"))
        _ = builder.setHttpClient(httpClient)
        _ = builder.setClock(clock)
        factory = builder.setApiKey(IntegrationHelper.dummyApiKey)
            .setKey(Key(matchingKey: kMatchingKey, bucketingKey: nil))
            .setConfig(splitConfig)
            .build()
        return factory!.client
    }

    private func destroy(_ client: SplitClient) {
        let semaphore = DispatchSemaphore(value: 0)
        client.destroy(completion: {
            _ = semaphore.signal()
        })
        semaphore.wait()
    }

    private func buildTestDispatcher() -> HttpClientTestDispatcher {
        var responses = [TestDispatcherResponse]()
        for data in responseSplitChanges() {
            let change = TargetingRulesChange(featureFlags: data,
                                              ruleBasedSegments: RuleBasedSegmentChange(segments: [], since: -1, till: -1))
            responses.append(TestDispatcherResponse(code: 200, data: Data(try! Json.encodeToJson(change).utf8)))
        }

        return { request in
            if request.isSplitEndpoint() {
                let index = self.getAndIncrement()
                if index < responses.count {
                    return responses[index]
                }
                let json = IntegrationHelper.loadSplitChangeFileJson(name: "splitchanges_1", sourceClass: IntegrationHelper())
                return TestDispatcherResponse(code: 200, data: Data(json!.utf8))
            }

            if request.isMySegmentsEndpoint() {
                return TestDispatcherResponse(code: 200, data: Data(IntegrationHelper.emptyMySegments.utf8))
            }

            if request.isAuthEndpoint() {
                return TestDispatcherResponse(code: 200, data: Data(IntegrationHelper.dummySseResponse().utf8))
            }

            return TestDispatcherResponse(code: 200)
        }
    }

    private func buildStreamingHandler() -> TestStreamResponseBindingHandler {
        return { request in
            return TestStreamResponseBinding.createFor(request: request, code: 200)
        }
    }

    private func responseSplitChanges() -> [SplitChange] {
        var changes = [SplitChange]()

        var prevChangeNumber: Int64 = 0
        for i in 0..<4 {
            let c = FileHelper.loadSplitChangeFile(sourceClass: self, fileName: "splitchanges_int_test")!
            c.since = c.till
            if prevChangeNumber != 0 {
                c.till = prevChangeNumber + kChangeNbInterval
                c.since = c.till
            }
            prevChangeNumber = c.till
            let split = c.splits[0]
            let even = ((i + 2) % 2 == 0)
            split.changeNumber = prevChangeNumber
            split.conditions![0].partitions![0].treatment = "on_\(i)"
            split.conditions![0].partitions![0].size = (even ? 100 : 0)
            split.conditions![0].partitions![1].treatment = "off_\(i)"
            split.conditions![0].partitions![1].size = (even ? 0 : 100)
            changes.append(c)
        }
        return changes
    }

    private func getAndIncrement() -> Int {
        var i = 0
        DispatchQueue.test.sync {
            i = self.reqChangesIndex
            self.reqChangesIndex += 1
        }
        return i
    }
}
