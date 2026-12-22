@testable import RunirHarness
import Testing
import TestSupport

/// Two runs on text X around one on text Y: what depends on the text?
@Suite(.limited) struct TwinsTests {
    private let ids = ["6F9619FF-8B86-4D01-B42D-00CF4FC964FF", "0E984725-C51C-4BF4-9960-E1C80E27ABA0", "7D444840-9DC0-41D1-B245-5FFDCE74FAD2"]

    @Test func noiseIsNotATrace() {
        // Another random id and another order of keys each time.
        #expect(Twins.judge("{\"id\":\"\(ids[0])\",\"a\":{},\"b\":[]}", "{\"id\":\"\(ids[1])\",\"b\":[],\"a\":{}}", "{\"a\":{},\"b\":[],\"id\":\"\(ids[2])\"}") == (true, true))
        // The same order twice by chance.
        #expect(Twins.judge("{\"a\":1,\"b\":2}", "{\"a\":1,\"b\":2}", "{\"b\":2,\"a\":1}") == (true, true))
        #expect(Twins.judge("10.5", "10.9", "10.7") == (true, true))
        #expect(Twins.judge("same", "same", "same") == (true, false) && Twins.judge(nil, nil, nil) == (true, false))
    }

    @Test func aTraceBesideNoiseIsFound() {
        #expect(!Twins.judge("hashx", "hashx", "hashy").same)
        #expect(!Twins.judge("10.5 hashx", "10.9 hashx", "10.7 hashy").same)
        #expect(!Twins.judge("{\"id\":\"\(ids[0])\",\"h\":\"hashx\"}", "{\"h\":\"hashx\",\"id\":\"\(ids[1])\"}", "{\"id\":\"\(ids[2])\",\"h\":\"hashy\"}").same)
        #expect(!Twins.judge("10 hashx-tail", "11 hashx-tail", "12 hashy-tail").same)
        #expect(!Twins.judge("", "", "left").same && !Twins.judge(nil, nil, "left").same && !Twins.judge("left", "left", nil).same)
    }
}
