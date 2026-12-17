import Foundation

public struct LocalNodeMaintenance:Identifiable,Sendable {
    public let id:String
    public let draining:Bool
    public let queued:Int
    public let active:Int
    public let uncertain:Int
    public let heartbeatFresh:Bool
    public var canResume:Bool {draining && heartbeatFresh && active==0 && uncertain==0}
}
