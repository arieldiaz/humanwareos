import Testing
@testable import HumanwareShared

/// A stand-in for the system: counts registrations and hands presses to
/// whatever is listening now.
@MainActor
private final class FakeHeadset {
    var deliver: HeadsetPressWatch.Deliver?
    var registered = 0, removed = 0

    func watch() -> HeadsetPressWatch {
        HeadsetPressWatch { [self] deliver in
            self.deliver = deliver
            registered += 1
            return { [self] in
                self.deliver = nil
                removed += 1
            }
        }
    }

    func press(_ press: HeadsetPress) { deliver?(press) }
}

@Test func playPausePauseStopAndMuteStopARecordingAndABarePlayOrUnmuteDoesNot() {
    #expect(HeadsetPress.allCases.filter(\.stopsRecording) == [.togglePlayPause, .pause, .stop, .muted])
    #expect(!HeadsetPress.play.stopsRecording && !HeadsetPress.unmuted.stopsRecording)
}

@Test func theNoticeSaysWhichFormOfPressArrived() {
    #expect(HeadsetPress.muted.notice == "a press on the headset (mute)")
    for press in [HeadsetPress.togglePlayPause, .pause, .stop] {
        #expect(press.notice == "a press on the headset (play/pause)")
    }
}

@MainActor @Test(arguments: [HeadsetPress.togglePlayPause, .pause, .stop, .muted])
func aPressWhileRecordingStopsItOnce(press: HeadsetPress) {
    let headset = FakeHeadset(), watch = headset.watch()
    var stops: [HeadsetPress] = []
    watch.begin { stops.append($0) }
    headset.press(press)
    // A second press, or the same press arriving in both forms, stops nothing more.
    headset.press(press)
    headset.press(.muted)
    #expect(stops == [press])
}

@MainActor @Test func aBarePlayOrAnUnmuteLeavesTheRecordingRunningAndALaterPressStillStopsIt() {
    let headset = FakeHeadset(), watch = headset.watch()
    var stops: [HeadsetPress] = []
    watch.begin { stops.append($0) }
    headset.press(.play)
    headset.press(.unmuted)
    #expect(stops.isEmpty && watch.isListening)
    headset.press(.togglePlayPause)
    #expect(stops == [.togglePlayPause])
}

@MainActor @Test func nothingIsRegisteredUntilARecordingBeginsOrAfterItEnds() {
    let headset = FakeHeadset(), watch = headset.watch()
    var stops = 0
    #expect(!watch.isListening && headset.registered == 0)
    watch.begin { _ in stops += 1 }
    #expect(watch.isListening && headset.registered == 1 && headset.removed == 0)
    let held = headset.deliver
    watch.end()
    #expect(!watch.isListening && headset.removed == 1)
    // A press iOS still delivers to the old registration stops nothing.
    held?(.togglePlayPause)
    watch.end()
    #expect(stops == 0 && headset.removed == 1)
}

@MainActor @Test func eachRecordingGetsItsOwnRegistrationAndTheNextOneCanBeStoppedAgain() {
    let headset = FakeHeadset(), watch = headset.watch()
    var first = 0, second = 0
    watch.begin { _ in first += 1 }
    headset.press(.pause)
    watch.end()
    watch.begin { _ in second += 1 }
    // Beginning again without an end in between removes the earlier registration first.
    watch.begin { _ in second += 1 }
    #expect(headset.registered == 3 && headset.removed == 2)
    headset.press(.muted)
    #expect(first == 1 && second == 1)
}
