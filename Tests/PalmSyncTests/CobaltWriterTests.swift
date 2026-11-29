import Foundation
import HotSyncCore
import Testing
@testable import PalmSync

// The write side (CobaltWriter.swift): the encoders against the bytes the
// T|X stores, the converters against the read side (read(write(limit(x)))
// == limit(x) for every kind), and the text the tool's commands take.

private func hex(_ s: String) -> Data { Data(hex: s)! }
private func hexString(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
private let chicago = TimeZone(identifier: "America/Chicago")!

private func bytes(_ columns: [CobaltColumnValue], _ id: UInt32) -> String? {
    columns.first { $0.id == id }.map { hexString($0.bytes) }
}

// MARK: - Encoders

@Test func littleEndianScalarsEncode() {
    #expect(CobaltBytes.data(uint8: 0x12) == hex("12"))
    #expect(CobaltBytes.data(int8: -1) == hex("ff"))
    #expect(CobaltBytes.data(uint16: 0x1234) == hex("3412"))
    #expect(CobaltBytes.data(uint32: 0x1234_5678) == hex("78563412"))
    #expect(CobaltBytes.data(bool: true) == hex("01"))
    #expect(CobaltBytes.data(bool: false) == hex("00"))
    #expect(CobaltBytes.data(vector: [hex("01020304"), hex("05060708")]) == hex("0102030405060708"))
    #expect(CobaltBytes.data(vector: []) == Data())
    // every scalar reads back
    #expect(CobaltBytes.uint16(CobaltBytes.data(uint16: 0xBEEF)) == 0xBEEF)
    #expect(CobaltBytes.uint32(CobaltBytes.data(uint32: 0xDEAD_BEEF)) == 0xDEAD_BEEF)
    #expect(CobaltBytes.int8(CobaltBytes.data(int8: -100)) == -100)
}

@Test func dateColumnsEncodeAsPackedPalmDatesWithFFFFForNone() {
    #expect(cobaltDateBytes(PalmDate(year: 2026, month: 12, day: 24)) == hex("98f5"))
    #expect(cobaltDateBytes(nil) == hex("ffff"))   // the To Do sample's toDoNoDueDate
    #expect(cobaltDate(cobaltDateBytes(nil)) == nil)
    #expect(cobaltDate(cobaltDateBytes(PalmDate(year: 1980, month: 5, day: 17))) == PalmDate(year: 1980, month: 5, day: 17))
}

@Test func dateTimeSecsEncodeAsPOSIXSecondsUTC() {
    let date = Date(timeIntervalSince1970: 1_795_683_600)
    #expect(cobaltDateTimeBytes(date) == hex("10f5076b"))
    #expect(cobaltDateTimeSeconds(Date(timeIntervalSince1970: -5)) == 0)
    #expect(cobaltDateTimeSeconds(Date(timeIntervalSince1970: 1e12)) == cobaltDateTimeNever - 1)
    // a local day and time in a zone, back to the instant
    let central = cobaltDateTime(PalmDate(year: 2026, month: 11, day: 26), PalmTime(hour: 3, minute: 0), in: TimeZone(identifier: "US/Central"))
    #expect(central == date)
    #expect(cobaltDateTimeBytes(cobaltDateTime(PalmDate(year: 2026, month: 11, day: 26), PalmTime(hour: 9, minute: 0), in: chicago)) == hex("7049086b"))
    // no time is midnight; in UTC it is how an untimed event is stored
    #expect(cobaltDateTimeBytes(cobaltDateTime(PalmDate(year: 2026, month: 12, day: 1), nil, in: cobaltUTC)) == hex("000e0e6b"))
    let c = cobaltDateTimeComponents(central, zone: chicago)
    #expect(c.date == PalmDate(year: 2026, month: 11, day: 26) && c.time == PalmTime(hour: 3, minute: 0))
}

@Test func varCharsEncodeAsPalmLatinWithTheNUL() {
    #expect(cobaltStringBytes("hello") == hex("68656c6c6f00"))
    #expect(cobaltStringBytes("") == hex("00"))
    #expect(cobaltStringBytes("Umlaut: ä ö ü ß") == hex("556d6c6175743a20e420f620fc20df00"))   // the memo the T|X accepted
    #expect(cobaltStringBytes("Café") == hex("436166e900"))
    #expect(cobaltStringBytes("a😀b") == hex("613f3f6200"))   // what Palm Latin lacks becomes "?" (two for a surrogate pair)
    #expect(cobaltStringBytes("hello", maxSize: 4) == hex("68656c00"))   // cut so the NUL fits
    #expect(cobaltString(cobaltStringBytes("Café")) == "Café")
}

@Test func theCountryCodeEncodesAsTheTXStoresIt() {
    #expect(cobaltCountryCodeBytes("US") == hex("5355"))
    #expect(cobaltCountryCode(cobaltCountryCodeBytes("DE")!) == "DE")
    #expect(cobaltCountryCodeBytes("USA") == nil)
    #expect(cobaltCountryCodeBytes("") == nil)
}

// MARK: - The tool's text

@Test func columnsAndCategoriesRenderAsTheToolTakesThem() {
    let hello = CobaltRecords.memoColumns(PalmMemo(text: "hello"))
    #expect(hello == [CobaltColumnValue(100, hex("68656c6c6f00"))])
    #expect(cobaltCommandColumns(hello) == "100=68656c6c6f00")   // the row the T|X accepted on 2026-11-28
    #expect(cobaltCommandColumns([CobaltColumnValue(100, hex("98f5")), CobaltColumnValue(500, hex("01"))]) == "100=98f5,500=01")
    #expect(cobaltCommandColumns([]) == "-")

    let map = CobaltCategoryMap([CobaltCategory(id: 0x10, name: "Business"), CobaltCategory(id: 0x11, name: "Personal")])
    #expect(cobaltCommandCategories(index: 2, map: map) == "17")
    #expect(cobaltCommandCategories(index: 1, map: map) == "16")
    #expect(cobaltCommandCategories(index: 0, map: map) == "-")
    #expect(cobaltCommandCategories(index: 9, map: map) == "-")   // an index the block does not have is Unfiled
    #expect(cobaltCommandCategories(index: 0, map: map, update: true) == "0")   // empties the row's set
    #expect(cobaltCommandCategories(index: 2, map: map, update: true) == "17")
}

// MARK: - Memos

@Test func memoRoundTripsThroughItsColumn() {
    let memo = PalmMemo(text: "Umlaut: ä ö ü ß\nsecond line")
    let columns = CobaltRecords.memoColumns(memo)
    #expect(bytes(columns, 100)?.hasPrefix("556d6c6175743a20e420f620fc20df0a") == true)
    let limited = CobaltRecords.limit(memo)
    #expect(limited == memo)
    #expect(CobaltRecords.memo(CobaltRecords.row(CobaltRecords.memoColumns(limited))).record == limited)
    #expect(CobaltRecords.limit(PalmMemo(text: "")) == PalmMemo(text: ""))
    // the text is cut to the column: 65534 bytes with the NUL
    let long = PalmMemo(text: String(repeating: "x", count: 70_000))
    #expect(CobaltRecords.memoColumns(long)[0].bytes.count == 0xFFFE)
    #expect(CobaltRecords.limit(long).text.count == 0xFFFD)
    #expect(PalmPIMFamily.cobalt.limit(long).text.count == 65533)
}

// MARK: - Calendar

private func roundTrips(_ event: CalendarEvent, zone: TimeZone = chicago, _ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
    let limited = CobaltRecords.limit(event, zone: zone)
    let row = CobaltRecords.row(CobaltRecords.calendarColumns(limited, zone: zone))
    let back = CobaltRecords.calendarEvent(row)
    #expect(back?.record == limited, comment, sourceLocation: sourceLocation)
    #expect(back?.warnings.isEmpty == true, comment, sourceLocation: sourceLocation)
}

@Test func timedEventColumnsAreTheReadSidesBytes() throws {
    let event = CalendarEvent(date: PalmDate(year: 2026, month: 11, day: 26),
                              time: .init(start: PalmTime(hour: 9, minute: 0), end: PalmTime(hour: 10, minute: 30)),
                              title: "Lunch", location: "Cafe")
    let columns = CobaltRecords.calendarColumns(event, zone: chicago)
    #expect(columns.map(\.id) == [10, 20, 30, 40, 50, 100, 110, 200, 210, 220, 230, 240, 400, 410, 420])
    #expect(bytes(columns, 10) == "00")
    #expect(bytes(columns, 20) == "00")
    #expect(bytes(columns, 30) == "7049086b")   // 09:00 CST as UTC, the bytes of the read test
    #expect(bytes(columns, 40) == "885e086b")
    #expect(bytes(columns, 50) == hexString(hex("416d65726963612f4368696361676f00")))   // "America/Chicago"
    #expect(bytes(columns, 100) == "ff")       // no alarm
    #expect(bytes(columns, 110) == "00")
    #expect(bytes(columns, 200) == "00")
    #expect(bytes(columns, 210) == "ffffff7f")
    #expect(bytes(columns, 400) == "4c756e636800")
    #expect(bytes(columns, 410) == "4361666500")
    #expect(bytes(columns, 420) == "00")       // no note: an empty text, so an update clears one
    #expect(CobaltRecords.limit(event, zone: chicago) == event)
    roundTrips(event)
    #expect(cobaltCommandColumns(columns).hasPrefix("10=00,20=00,30=7049086b,40=885e086b,50=416d65726963612f4368696361676f00,100=ff,"))
}

@Test func repeatingEventWithExceptionsRoundTripsInChicago() {
    var event = CalendarEvent(date: PalmDate(year: 2026, month: 11, day: 26),
                              time: .init(start: PalmTime(hour: 9, minute: 0), end: PalmTime(hour: 10, minute: 30)),
                              title: "Gym", note: "Bring shoes",
                              alarm: .init(advance: 15, unit: .minutes),
                              repeatRule: .init(type: .weekly, endDate: PalmDate(year: 2027, month: 3, day: 31), frequency: 1, on: 0x2A, weekStart: 0),
                              exceptions: [PalmDate(year: 2026, month: 12, day: 4), PalmDate(year: 2026, month: 12, day: 11)])
    let columns = CobaltRecords.calendarColumns(event, zone: chicago)
    #expect(bytes(columns, 10) == "01")
    #expect(bytes(columns, 100) == "0f")
    #expect(bytes(columns, 110) == "00")
    #expect(bytes(columns, 200) == "02")
    #expect(bytes(columns, 220) == "01")
    #expect(bytes(columns, 230) == "2a")       // 09:00 CST is the same day in UTC: no shift
    #expect(bytes(columns, 300) == "70d5126b" + "f00f1c6b")   // the exception dates at the start time, as the read test has them
    // the end date carries the start time, and reads back as the day
    let endDate = cobaltDateTime(hex(bytes(columns, 210)!))!
    #expect(cobaltDateTimeComponents(endDate, zone: chicago) == (PalmDate(year: 2027, month: 3, day: 31), PalmTime(hour: 9, minute: 0)))
    #expect(CobaltRecords.limit(event, zone: chicago) == event)
    roundTrips(event)

    event.repeatRule?.endDate = nil
    #expect(bytes(CobaltRecords.calendarColumns(event, zone: chicago), 210) == "ffffff7f")   // forever
    roundTrips(event)
    event.alarm = .init(advance: 1, unit: .days)
    #expect(bytes(CobaltRecords.calendarColumns(event, zone: chicago), 100) == "01")
    #expect(bytes(CobaltRecords.calendarColumns(event, zone: chicago), 110) == "02")
    roundTrips(event)
}

@Test func untimedEventIsMidnightUTCWithNoZone() {
    let event = CalendarEvent(date: PalmDate(year: 2026, month: 12, day: 1), title: "Holiday",
                              alarm: .init(advance: 1, unit: .days),
                              repeatRule: .init(type: .yearly, endDate: nil, frequency: 1))
    let columns = CobaltRecords.calendarColumns(event, zone: chicago)
    #expect(bytes(columns, 20) == "01")
    #expect(bytes(columns, 30) == "000e0e6b")   // 2026-12-01 00:00 UTC, the read test's untimed row
    #expect(bytes(columns, 40) == "000e0e6b")
    #expect(bytes(columns, 50) == "00")          // the Date Book sample writes no zone for an untimed event
    #expect(bytes(columns, 200) == "05")
    #expect(CobaltRecords.limit(event, zone: chicago) == event)
    roundTrips(event)
    // read back in any zone, the day is the day
    let row = CobaltRecords.row(columns)
    #expect(CobaltRecords.calendarEvent(row)?.record.date == PalmDate(year: 2026, month: 12, day: 1))
    roundTrips(event, zone: TimeZone(identifier: "Pacific/Auckland")!)
    roundTrips(event, zone: TimeZone(identifier: "Pacific/Honolulu")!)
}

@Test func eveningRepeatsShiftTheirDayToUTCAndBack() {
    // Monday 2026-11-30 20:00 in Chicago is Tuesday 02:00 UTC: the weekly mask moves a day
    var event = CalendarEvent(date: PalmDate(year: 2026, month: 11, day: 30),
                              time: .init(start: PalmTime(hour: 20, minute: 0), end: PalmTime(hour: 21, minute: 0)),
                              title: "Band", repeatRule: .init(type: .weekly, frequency: 1, on: 0x2A))   // Mon Wed Fri
    var columns = CobaltRecords.calendarColumns(event, zone: chicago)
    #expect(bytes(columns, 230) == "54")   // Tue Thu Sat
    #expect(CobaltRecords.calendarEvent(CobaltRecords.row(columns))?.record.repeatRule?.on == 0x2A)
    roundTrips(event)
    // Saturday wraps round to Sunday
    event.repeatRule?.on = 0x40
    #expect(bytes(CobaltRecords.calendarColumns(event, zone: chicago), 230) == "01")
    roundTrips(event)
    // in a zone east of UTC an early event moves the other way: Monday 01:00 in Auckland is Sunday UTC
    let auckland = TimeZone(identifier: "Pacific/Auckland")!
    event.time = .init(start: PalmTime(hour: 1, minute: 0), end: PalmTime(hour: 2, minute: 0))
    event.repeatRule?.on = 0x02   // Monday
    #expect(bytes(CobaltRecords.calendarColumns(event, zone: auckland), 230) == "01")   // Sunday
    roundTrips(event, zone: auckland)
    // the last Monday of the month becomes the first Tuesday in UTC and comes back
    event.time = .init(start: PalmTime(hour: 20, minute: 0), end: PalmTime(hour: 21, minute: 0))
    event.repeatRule = .init(type: .monthlyByDay, frequency: 1, on: 4 * 7 + 1)
    columns = CobaltRecords.calendarColumns(event, zone: chicago)
    #expect(bytes(columns, 230) == "02")
    roundTrips(event)
    // the n-th weekday that is not the last: the 4th Thursday 2026-11-26 at 20:00 is the 4th Friday in UTC
    event.date = PalmDate(year: 2026, month: 11, day: 26)
    event.repeatRule = .init(type: .monthlyByDay, frequency: 1, on: 3 * 7 + 4)
    #expect(bytes(CobaltRecords.calendarColumns(event, zone: chicago), 230) == String(format: "%02x", 3 * 7 + 5))
    roundTrips(event)
    // monthly by date and daily are left alone
    event.repeatRule = .init(type: .monthlyByDate, frequency: 2, on: 0)
    roundTrips(event)
    event.repeatRule = .init(type: .daily, frequency: 3, on: 0)
    roundTrips(event)
    // an untimed repeat is never shifted
    event.time = nil
    event.repeatRule = .init(type: .weekly, frequency: 1, on: 0x40)
    #expect(bytes(CobaltRecords.calendarColumns(event, zone: chicago), 230) == "40")
    roundTrips(event)
}

@Test func eventLimitDropsBlobsAndCutsTexts() {
    var event = CalendarEvent(date: PalmDate(year: 2026, month: 11, day: 21),
                              time: .init(start: PalmTime(hour: 23, minute: 0), end: PalmTime(hour: 1, minute: 0)),   // past midnight
                              title: String(repeating: "t", count: 300), note: "Caf😀", location: "Downtown")
    event.timezone = PalmTimezone(offsetMinutes: -480, name: "Vancouver")
    event.blobs.append(PalmBlob(type: "Bd02", data: Data([1, 2])))
    event.alarm = .init(advance: 200, unit: .minutes)
    let limited = CobaltRecords.limit(event, zone: chicago)
    #expect(limited.blobs.isEmpty)
    #expect(limited.title?.count == 255)
    #expect(limited.location == "Downtown")
    #expect(limited.note == "Caf??")
    #expect(limited.alarm == .init(advance: 127, unit: .minutes))
    #expect(limited.time == event.time)
    #expect(limited.date == event.date)
    roundTrips(event)
    // the end past midnight is the next day on the wire
    let columns = CobaltRecords.calendarColumns(event, zone: chicago)
    let start = cobaltDateTime(hex(bytes(columns, 30)!))!, end = cobaltDateTime(hex(bytes(columns, 40)!))!
    #expect(end.timeIntervalSince(start) == 2 * 3600)
    // the family hands the same limit to the engine
    #expect(PalmPIMFamily.cobalt.limit(event) == CobaltRecords.limit(event, zone: .current))
    let synced = SyncedEvent(event, category: "Work")
    let syncedLimited = PalmPIMFamily.cobalt.eventLimit?(synced)
    #expect(syncedLimited?.title?.count == 255)
    #expect(syncedLimited?.location == "Downtown")
    #expect(syncedLimited?.category == "Work")
    #expect(PalmPIMFamily.garnet.eventLimit == nil)
}

// MARK: - Tasks

@Test func completedTaskWithDueDateRoundTrips() {
    let today = PalmDate(year: 2026, month: 11, day: 28)
    let task = PalmTask(title: "Taxes", note: "Note", priority: 3, dueDate: PalmDate(year: 2026, month: 12, day: 24), completedDate: today)
    let columns = CobaltRecords.taskColumns(task)
    #expect(columns.map(\.id) == [100, 200, 300, 400, 500])
    #expect(bytes(columns, 100) == "98f5")
    #expect(bytes(columns, 200) == "03")
    #expect(bytes(columns, 300) == "546178657300")
    #expect(bytes(columns, 400) == "4e6f746500")
    #expect(bytes(columns, 500) == "01")
    #expect(cobaltCommandColumns(columns) == "100=98f5,200=03,300=546178657300,400=4e6f746500,500=01")
    let limited = CobaltRecords.limit(task, completedOn: today)
    #expect(limited == task)
    #expect(CobaltRecords.task(CobaltRecords.row(CobaltRecords.taskColumns(limited)), completedOn: today).record == limited)
}

@Test func taskLimitDropsWhatCobaltHasNoColumnFor() {
    let today = PalmDate(year: 2026, month: 11, day: 28)
    var task = PalmTask(title: "Call", note: "", priority: 9, dueDate: nil,
                        completedDate: PalmDate(year: 2026, month: 11, day: 20),
                        alarm: .init(time: PalmTime(hour: 9, minute: 0), daysEarlier: 1),
                        repeatRule: (PalmDate(year: 2026, month: 11, day: 1), .init(type: .weekly, frequency: 1, on: 0x02)))
    task.otherFlags = 0x01
    let columns = CobaltRecords.taskColumns(task)
    #expect(bytes(columns, 100) == "ffff")   // no due date
    #expect(bytes(columns, 200) == "05")     // clamped
    #expect(bytes(columns, 400) == "00")     // an empty note is still sent
    #expect(bytes(columns, 500) == "01")
    let limited = CobaltRecords.limit(task, completedOn: today)
    #expect(limited.alarm == nil)
    #expect(limited.repeatRule == nil)
    #expect(limited.otherFlags == 0)
    #expect(limited.priority == 5)
    #expect(limited.dueDate == nil)
    #expect(limited.completedDate == today)   // Cobalt keeps only the flag: completed on the sync day
    #expect(limited.title == "Call" && limited.note == "")
    #expect(CobaltRecords.task(CobaltRecords.row(CobaltRecords.taskColumns(limited)), completedOn: today).record == limited)
    // an open task has no completion date whatever the day
    task.completedDate = nil
    #expect(bytes(CobaltRecords.taskColumns(task), 500) == "00")
    #expect(CobaltRecords.limit(task, completedOn: today).completedDate == nil)
    // the family's limits
    #expect(PalmPIMFamily.cobalt.limit(task).alarm == nil)
    let synced = SyncedTask(task, category: "Home")
    let syncedLimited = PalmPIMFamily.cobalt.taskLimit?(synced)
    #expect(syncedLimited?.alarm == nil && syncedLimited?.repeatRule == nil)
    #expect(syncedLimited?.priority == 5)
    #expect(syncedLimited?.category == "Home")
}

// MARK: - Contacts

private func phone(_ c: inout Contact, _ i: Int, _ label: ContactsBuilder.PhoneLabel, _ value: String) {
    c[[.phone1, .phone2, .phone3, .phone4, .phone5, .phone6, .phone7][i]] = value
    c.setPhoneLabel(i, label.rawValue)
}

@Test func contactColumnsPlacePhonesBySlotPolicy() throws {
    var c = Contact(fields: [.lastName: "Doe", .firstName: "Jane", .company: "ACME", .title: "CTO",
                             .website: "http://j.example", .custom1: "c", .note: "Note"])
    phone(&c, 0, .mobile, "555-3333")
    phone(&c, 1, .home, "555-1111")
    phone(&c, 2, .work, "555-2222")
    phone(&c, 3, .email, "jane@example.com")
    phone(&c, 4, .pager, "555-4444")
    c.showPhone = 0
    c[.address1] = "1 Main St"
    c[.city1] = "Springfield"
    c.setAddressLabel(0, ContactsBuilder.AddressLabel.home.rawValue)
    c[.address2] = "Po Box 1"
    c.setAddressLabel(1, ContactsBuilder.AddressLabel.other.rawValue)
    c[.im1] = "jane"
    c.setIMLabel(0, ContactsBuilder.IMLabel.aim.rawValue)
    c.birthday = .init(date: PalmDate(year: 1980, month: 5, day: 17), reminderAdvance: nil, advanceUnits: 0)
    c.blobs.append(CobaltRecords.anniversaryBlob(PalmDate(year: 2005, month: 6, day: 18)))

    let columns = CobaltRecords.contactColumns(c)
    #expect(columns.count == 47)
    #expect(columns.map(\.id) == columns.map(\.id).sorted())
    #expect(bytes(columns, 200) == "446f6500")
    #expect(bytes(columns, 400) == "4a616e6500")
    #expect(bytes(columns, 3000) == "41434d4500")
    #expect(bytes(columns, 3100) == "43544f00")
    #expect(bytes(columns, 800) == "3535352d3131313100")    // home phone
    #expect(bytes(columns, 3700) == "3535352d3232323200")   // work phone
    #expect(bytes(columns, 900) == "3535352d3333333300")    // the mobile in the home mobile slot
    #expect(bytes(columns, 1100) == "6a616e65406578616d706c652e636f6d00")
    #expect(bytes(columns, 6800) == "3535352d3434343400")
    #expect(bytes(columns, 6500) == "00")                   // other phone: empty, sent anyway
    #expect(bytes(columns, 1400) == hexString(hex("31204d61696e20537400")))
    #expect(bytes(columns, 1500) == "537072696e676669656c6400")
    #expect(bytes(columns, 6000) == hexString(hex("506f20426f78203100")))
    #expect(bytes(columns, 3200) == "00")                   // no work address
    #expect(bytes(columns, 7600) == "6a616e6500")
    #expect(bytes(columns, 8500) == "687474703a2f2f6a2e6578616d706c6500")
    #expect(bytes(columns, 6900) == "6300")
    #expect(bytes(columns, 9000) == "4e6f746500")
    #expect(bytes(columns, 2000) == "b198")
    #expect(bytes(columns, 1900) == "d2ca")
    // never written: prefix, middle, suffix, nickname, profession, assistant name, display phone, UI and Yomi columns
    for id: UInt32 in [100, 300, 500, 600, 700, 4100, 9100, 9200, 10000, 10100, 10200, 11000] {
        #expect(bytes(columns, id) == nil, "column \(id)")
    }

    // the read side puts the phones in column order: home, work, mobile, e-mail, pager
    let limited = CobaltRecords.limit(c)
    #expect(limited[.phone1] == "555-1111" && limited.phoneLabel(0) == ContactsBuilder.PhoneLabel.home.rawValue)
    #expect(limited[.phone2] == "555-2222" && limited.phoneLabel(1) == ContactsBuilder.PhoneLabel.work.rawValue)
    #expect(limited[.phone3] == "555-3333" && limited.phoneLabel(2) == ContactsBuilder.PhoneLabel.mobile.rawValue)
    #expect(limited[.phone4] == "jane@example.com")
    #expect(limited[.phone5] == "555-4444")
    #expect(limited.showPhone == 0)
    #expect(limited[.address2] == "Po Box 1" && limited.addressLabel(1) == ContactsBuilder.AddressLabel.other.rawValue)
    #expect(limited.birthday == c.birthday)
    #expect(CobaltRecords.anniversary(of: limited) == PalmDate(year: 2005, month: 6, day: 18))
    #expect(limited.blobs.count == 1)
    #expect(CobaltRecords.contact(CobaltRecords.row(CobaltRecords.contactColumns(limited))).record == limited)
    #expect(try Contact(data: limited.encode()) == limited)
}

@Test func contactWithMorePhonesThanTheSlotsHoldLosesTheRest() {
    var c = Contact(fields: [.lastName: "Many"])
    phone(&c, 0, .home, "h1")
    phone(&c, 1, .home, "h2")      // falls to the other phone
    phone(&c, 2, .home, "h3")      // dropped
    phone(&c, 3, .mobile, "m1")
    phone(&c, 4, .mobile, "m2")
    phone(&c, 5, .mobile, "m3")
    phone(&c, 6, .mobile, "m4")    // dropped: three mobile slots
    let columns = CobaltRecords.contactColumns(c)
    #expect(bytes(columns, 800) == "683100")
    #expect(bytes(columns, 6500) == "683200")
    #expect(bytes(columns, 900) == "6d3100")
    #expect(bytes(columns, 3800) == "6d3200")
    #expect(bytes(columns, 6600) == "6d3300")
    #expect(bytes(columns, 4200) == "00")   // the assistant phone is for Other and Main, not a third home phone
    let limited = CobaltRecords.limit(c)
    let phones = (0..<7).compactMap { i -> (String, UInt8)? in
        limited[[.phone1, .phone2, .phone3, .phone4, .phone5, .phone6, .phone7][i]].map { ($0, limited.phoneLabel(i)) }
    }
    #expect(phones.map(\.0) == ["h1", "h2", "m1", "m2", "m3"])
    #expect(phones.map(\.1) == [ContactsBuilder.PhoneLabel.home.rawValue, ContactsBuilder.PhoneLabel.other.rawValue,
                                ContactsBuilder.PhoneLabel.mobile.rawValue, ContactsBuilder.PhoneLabel.mobile.rawValue,
                                ContactsBuilder.PhoneLabel.mobile.rawValue])
    #expect(CobaltRecords.contact(CobaltRecords.row(CobaltRecords.contactColumns(limited))).record == limited)
    #expect(CobaltRecords.limit(limited) == limited)

    // Main and Other share the other phone and the assistant's; a third is dropped; e-mails have four slots
    var d = Contact(fields: [.lastName: "Main"])
    phone(&d, 0, .main, "main")
    phone(&d, 1, .other, "other")
    phone(&d, 2, .other, "third")
    phone(&d, 3, .email, "e1")
    phone(&d, 4, .email, "e2")
    phone(&d, 5, .email, "e3")
    phone(&d, 6, .email, "e4")
    let dColumns = CobaltRecords.contactColumns(d)
    #expect(bytes(dColumns, 6500) == "6d61696e00")
    #expect(bytes(dColumns, 4200) == "6f74686572" + "00")
    #expect([1100, 1200, 1300, 4000].map { bytes(dColumns, $0) } == ["653100", "653200", "653300", "653400"])
    let dLimited = CobaltRecords.limit(d)
    #expect(dLimited[.phone1] == "main" && dLimited.phoneLabel(0) == ContactsBuilder.PhoneLabel.other.rawValue)   // the other phone reads before the e-mails
    #expect(dLimited[.phone2] == "e1" && dLimited[.phone5] == "e4")
    #expect(dLimited[.phone6] == "other" && dLimited.phoneLabel(5) == ContactsBuilder.PhoneLabel.other.rawValue)   // the assistant's phone
    #expect(dLimited[.phone7] == nil)
    #expect(CobaltRecords.limit(dLimited) == dLimited)
}

@Test func contactAddressesIMsAndExtrasFollowTheirPolicies() {
    var c = Contact(fields: [.lastName: "Roe", .custom4: "c4", .custom5: "c5", .custom9: "c9"])
    c[.address1] = "Home 1"
    c.setAddressLabel(0, ContactsBuilder.AddressLabel.home.rawValue)
    c[.address2] = "Home 2"          // a second home address takes the other group
    c.setAddressLabel(1, ContactsBuilder.AddressLabel.home.rawValue)
    c[.city3] = "Worktown"           // the work address, in slot 3
    c.setAddressLabel(2, ContactsBuilder.AddressLabel.work.rawValue)
    c[.im1] = "a1"
    c.setIMLabel(0, ContactsBuilder.IMLabel.aim.rawValue)
    c[.im2] = "a2"                   // a second AIM name goes to Jabber
    c.setIMLabel(1, ContactsBuilder.IMLabel.aim.rawValue)
    c.birthday = .init(date: PalmDate(year: 1990, month: 1, day: 2), reminderAdvance: 3, advanceUnits: 2)
    c.blobs.append(PalmBlob(type: Contact.pictureBlobType, data: Data([9, 9, 9])))
    c.showPhone = 3

    let columns = CobaltRecords.contactColumns(c)
    #expect(bytes(columns, 1400) == "486f6d65203100")
    #expect(bytes(columns, 6000) == "486f6d65203200")
    #expect(bytes(columns, 3300) == "576f726b746f776e00")
    #expect(bytes(columns, 3200) == "00")
    #expect(bytes(columns, 7600) == "613100")
    #expect(bytes(columns, 7900) == "613200")
    #expect(bytes(columns, 7200) == "633400")
    #expect(bytes(columns, 1900) == "ffff")   // no anniversary
    #expect(bytes(columns, 2000) == hexString(cobaltDateBytes(PalmDate(year: 1990, month: 1, day: 2))))

    let limited = CobaltRecords.limit(c)
    #expect(limited[.address1] == "Home 1" && limited.addressLabel(0) == ContactsBuilder.AddressLabel.home.rawValue)
    #expect(limited[.city2] == "Worktown" && limited.addressLabel(1) == ContactsBuilder.AddressLabel.work.rawValue)
    #expect(limited[.address3] == "Home 2" && limited.addressLabel(2) == ContactsBuilder.AddressLabel.other.rawValue)
    #expect(limited[.im1] == "a1" && limited.imLabel(0) == ContactsBuilder.IMLabel.aim.rawValue)
    #expect(limited[.im2] == "a2" && limited.imLabel(1) == ContactsBuilder.IMLabel.other.rawValue)
    #expect(limited[.custom4] == "c4")
    #expect(limited[.custom5] == nil && limited[.custom9] == nil)
    #expect(limited.birthday == .init(date: PalmDate(year: 1990, month: 1, day: 2), reminderAdvance: nil, advanceUnits: 0))
    #expect(limited.blobs.isEmpty)
    #expect(limited.showPhone == 0)
    #expect(CobaltRecords.contact(CobaltRecords.row(CobaltRecords.contactColumns(limited))).record == limited)
    #expect(CobaltRecords.limit(limited) == limited)

    // three addresses of one label: the third is dropped
    var e = Contact(fields: [.lastName: "Three"])
    for (i, field) in [Contact.Field.address1, .address2, .address3].enumerated() {
        e[field] = "W\(i)"
        e.setAddressLabel(i, ContactsBuilder.AddressLabel.work.rawValue)
    }
    let eLimited = CobaltRecords.limit(e)
    #expect(eLimited[.address1] == "W0" && eLimited.addressLabel(0) == ContactsBuilder.AddressLabel.work.rawValue)
    #expect(eLimited[.address2] == "W1" && eLimited.addressLabel(1) == ContactsBuilder.AddressLabel.other.rawValue)
    #expect(eLimited[.address3] == nil)

    // the family's limits
    #expect(PalmPIMFamily.cobalt.limit(c) == limited)
    let synced = SyncedContact(c, category: "Friends")
    let syncedLimited = PalmPIMFamily.cobalt.contactLimit?(synced)
    #expect(syncedLimited?.addresses.count == 3)
    #expect(syncedLimited?.instantMessages.map(\.value) == ["a1", "a2"])
    #expect(syncedLimited?.category == "Friends")
    #expect(PalmPIMFamily.garnet.contactLimit == nil)
}

@Test func textsAreCutToTheirColumns() {
    var c = Contact(fields: [.lastName: String(repeating: "L", count: 400), .note: String(repeating: "n", count: 70_000)])
    c[.phone1] = "x"
    let columns = CobaltRecords.contactColumns(c)
    #expect(bytes(columns, 200)?.count == 0x100 * 2)
    #expect(columns.first { $0.id == 9000 }?.bytes.count == 0xFFFE)
    let limited = CobaltRecords.limit(c)
    #expect(limited[.lastName]?.count == 255)
    #expect(limited[.note]?.count == 0xFFFD)
    #expect(limited[.phone1] == "x" && limited.phoneLabel(0) == ContactsBuilder.PhoneLabel.work.rawValue)   // label 0 is Work
    let task = PalmTask(title: String(repeating: "T", count: 300))
    #expect(CobaltRecords.limit(task).title.count == 255)
}
