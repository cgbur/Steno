import Foundation
import IOKit.pwr_mgt

// One lease per active audio source. An input failure must not let the
// system idle while the other source is still capturing or draining.
final class CaptureActivity {
  private let id: IOPMAssertionID

  init?() {
    var assertion = IOPMAssertionID(0)
    let result = IOPMAssertionCreateWithName(
      kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
      IOPMAssertionLevel(kIOPMAssertionLevelOn),
      "Steno is transcribing audio" as CFString,
      &assertion)
    guard result == kIOReturnSuccess else {
      NSLog("Steno could not request idle sleep prevention (%d)", result)
      return nil
    }
    id = assertion
  }

  deinit { IOPMAssertionRelease(id) }
}
