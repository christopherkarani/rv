import RVMicroVMCore
import Testing

@Test func bootTimesReadAsOneLineOfMilliseconds() {
    let times = BoxBootTimes(machine: .milliseconds(1_240), folder: .seconds(2), sites: .microseconds(900))
    #expect(times.line == "boot: vm 1240 ms, folder 2000 ms, sites 0 ms\n")
}
