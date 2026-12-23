import Foundation

// These tests exercise launch policy and bounded focus intents only. They never
// load a launch agent or touch the installed app/state.
enum RemindersNativeIO {
    static func privateFile(_ path:String,limit:Int=65536)throws->Data {throw CocoaError(.fileNoSuchFile)}
    static func privateDirectory(_ path:String)throws {throw CocoaError(.fileNoSuchFile)}
}
@main enum ManagedLaunchTests {
    static func main() throws {
        func check(_ value:Bool) {precondition(value)}
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("App")
        let nested = root.appendingPathComponent("Resources")
        let file = nested.appendingPathComponent("payload")
        let fm = FileManager.default
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data([1]).write(to: file)
        let mutations: [() throws -> Void] = [
            { try Data([2]).write(to: file) },
            { try Data([3]).write(to: file, options: .atomic) },
            { try Data([4]).write(to: nested.appendingPathComponent("new")) },
            { try fm.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path) },
            { try fm.removeItem(at: file) }
        ]
        for mutate in mutations {
            let watch = BundleChangeMonitor(root)!
            check(watch.unchanged && watch.unchanged)
            _ = try Data(contentsOf: file, options: .mappedIfSafe)
            check(watch.unchanged)
            try mutate()
            check(!watch.unchanged && !watch.unchanged)
        }
        try fm.createSymbolicLink(at: file, withDestinationURL: root)
        check(BundleChangeMonitor(root) == nil)
        let session = Data("boot".utf8)
        check(ManagedLaunch.shouldStayStopped(background:true,session:session,marker:session,updating:false))
        check(!ManagedLaunch.shouldStayStopped(background:false,session:session,marker:session,updating:false))
        check(!ManagedLaunch.shouldStayStopped(background:true,session:session,marker:nil,updating:false))
        check(!ManagedLaunch.shouldStayStopped(background:true,session:session,marker:Data(),updating:false))
        check(!ManagedLaunch.shouldStayStopped(background:true,session:session,marker:session,updating:true))
        let executable="/synthetic/Applications/ARL.app/Contents/MacOS/ARL"
        var agent:[String:Any] = ["Label":"local.arl.runtime","ProgramArguments":[executable,"--background"],"RunAtLoad":true,"KeepAlive":["SuccessfulExit":false],"ThrottleInterval":10]
        func bytes()throws->Data {try PropertyListSerialization.data(fromPropertyList:agent,format:.xml,options:0)}
        check(ManagedLaunch.validAgent(try bytes(),executable:executable))
        agent["ProgramArguments"]=[executable,"--unreviewed"]
        check(!ManagedLaunch.validAgent(try bytes(),executable:executable))
        agent["ProgramArguments"]=[executable,"--background"];agent["KeepAlive"]=true
        check(!ManagedLaunch.validAgent(try bytes(),executable:executable))
        let status="state = running\nprogram = \(executable)\npid = 12345\n"
        check(ManagedLaunch.managedPID(status,executable:executable)==12345)
        check(ManagedLaunch.managedPID(status,executable:"/other")==nil)
        check(ManagedLaunch.managedPID("program = \(executable)\nstate = not running",executable:executable)==nil)
        let now=Date(timeIntervalSince1970:1000)
        func intent(_ created:Any,extra:Bool=false)throws->Data {
            var p:[String:Any] = ["nonce":UUID().uuidString,"created_at":created]
            if extra {p["action"]="execute"}
            return try JSONSerialization.data(withJSONObject:p)
        }
        check(ManagedLaunch.validIntent(try intent(999),now:now))
        for stale in [980,1001] {check(!ManagedLaunch.validIntent(try intent(stale),now:now))}
        check(!ManagedLaunch.validIntent(try intent(true),now:now))
        check(!ManagedLaunch.validIntent(try intent(999,extra:true),now:now))
        print("managed launch policy, current PID and expiring window intent checks passed")
    }
}
