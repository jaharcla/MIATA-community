import Foundation

/// One viewer, one bounded recent frame, memory only. Never a screen history.
struct DesktopLiveBuffer {
    struct Frame {
        let id:Int
        let captured:Double
        let received:Double
        let media:String
        let encoded:String
    }
    private(set) var viewer:String?
    private(set) var opened:Double=0
    private(set) var expires:Double=0
    private(set) var lastNodePoll:Double=0
    private(set) var frame:Frame?
    mutating func prune(now:Double) {
        if viewer != nil && now>=expires {clear()}
        if let frame,now-frame.captured>12 {self.frame=nil}
    }
    mutating func clear() {
        viewer=nil;opened=0;expires=0;lastNodePoll=0;frame=nil
    }
    mutating func close(_ id:String) {
        if viewer==id {clear()}
    }
    mutating func open(_ id:String,now:Double)->Bool {
        prune(now:now)
        guard UUID(uuidString:id) != nil,viewer==nil || viewer==id else {return false}
        if viewer==nil {viewer=id;opened=now;frame=nil;lastNodePoll=0}
        expires=now+12
        return true
    }
    mutating func demand(now:Double)->[String:Any] {
        prune(now:now)
        guard let viewer else {return ["active":false]}
        lastNodePoll=now
        return ["active":true,"viewer":viewer,"notBefore":opened-2]
    }
    mutating func accept(viewer id:String,frameID:Int,captured:Double,media:String,encoded:String,now:Double)->Bool {
        prune(now:now)
        guard viewer==id,frameID>0,captured.isFinite,captured>=opened-2,
              captured<=now+2,now-captured<=10,
              frame.map({captured>$0.captured && now-$0.received>=0.6}) ?? true,
              encoded.utf8.count<=1_398_104,let bytes=Data(base64Encoded:encoded),
              !bytes.isEmpty,bytes.count<=1_048_576 else {return false}
        let valid=(media=="image/jpeg" && bytes.starts(with:[0xff,0xd8,0xff])) ||
                  (media=="image/png" && bytes.starts(with:[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]))
        guard valid else {return false}
        frame=Frame(id:frameID,captured:captured,received:now,media:media,encoded:encoded)
        return true
    }
    mutating func read(after:Int,now:Double)->[String:Any] {
        prune(now:now)
        let online=lastNodePoll>0 && now-lastNodePoll<8
        var result:[String:Any]=["status":online ? "waiting":"disconnected","serverTime":now]
        if let frame {
            let age=max(0,now-frame.captured)
            result["status"]=online ? (age<=3 ? "recent":"delayed"):"disconnected"
            result["frameId"]=frame.id
            result["capturedAt"]=frame.captured
            result["ageSeconds"]=age
            result["captureToGatewayMs"]=max(0,(frame.received-frame.captured)*1000)
            result["mediaType"]=frame.media
            if online && frame.id != after {result["image"]=frame.encoded}
        }
        return result
    }
}
