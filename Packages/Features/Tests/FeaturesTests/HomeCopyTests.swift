import AppCore
import FeatureHome
import FeatureSupport
import Testing

@Suite struct HomeCopyTests {
    @Test func homeMeetingCardNamesEveryDetectedService() {
        for app in MeetingApp.allCases where app != .browser {
            #expect(HomeCopy.meetingDetail.contains(app.badgeTitle))
        }
        #expect(HomeCopy.meetingDetail.contains("browser"))
    }
}
