import Foundation
import XCTest
@testable import MiataCore

final class CloudStopOutcomeTests:XCTestCase {
    func testReceiptAndPostCompletionObservationAreSeparate() {
        let time=Date()
        let stop=NodeJob(id:"stop",node:"fixture",operation:"cloud.github.stop",state:"succeeded",
            createdAt:time,output:#"{"state":"stop_requested","name":"fixture-space","repository":"owner/repo"}"#,
            finishedAt:time.addingTimeInterval(10))
        func inventory(_ id:String,_ offset:Double,_ output:String,_ node:String="fixture")->NodeJob {
            NodeJob(id:id,node:node,operation:"cloud.github.inventory",state:"succeeded",
                createdAt:time.addingTimeInterval(offset),output:output)
        }
        let shutdown=#"{"codespaces":{"state":"authenticated","count":1,"spaces":[{"name":"fixture-space","state":"Shutdown","repository":"owner/repo"}]}}"#
        let available=#"{"codespaces":{"state":"authenticated","count":1,"spaces":[{"name":"fixture-space","state":"Available","repository":"owner/repo"}]}}"#
        var snapshot=NodeSnapshot(jobs:["old":inventory("old",5,shutdown),"other":inventory("other",20,shutdown,"other-node")])
        func inspect(_ job:NodeJob?=nil)->CloudStopOutcome {
            CloudStopOutcome.inspect(node:"fixture",name:"fixture-space",repository:"owner/repo",job:job ?? stop,snapshot:snapshot)
        }
        XCTAssertEqual(inspect().request,"Stop request accepted")
        XCTAssertNil(inspect().observedAt)
        snapshot.jobs["fresh"]=inventory("fresh",15,available)
        XCTAssertEqual(inspect().observation,"Reported state: Available")
        snapshot.jobs["fresh"]=inventory("fresh",16,shutdown)
        XCTAssertEqual(inspect().observation,"Shutdown observed")
        snapshot.jobs["fresh"]=inventory("fresh",17,#"{"codespaces":{"state":"authenticated","count":0,"spaces":[]}}"#)
        XCTAssertNil(inspect().observedAt)
        var invalid=stop
        invalid.output=#"{"state":"stop_requested","name":"other-space","repository":"owner/repo"}"#
        XCTAssertEqual(inspect(invalid).request,"Stop request outcome unverified")
        var legacy=stop
        legacy.finishedAt=nil
        XCTAssertNil(inspect(legacy).observedAt)
    }
}
