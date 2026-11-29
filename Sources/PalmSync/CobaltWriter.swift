import Foundation
import HotSyncCore

// The write side of CobaltRecords.swift: a Garnet record (PalmMemo,
// CalendarEvent, PalmTask, Contact) becomes the column values of a Cobalt
// schema row, as hotsync-session's `cobaltinsert` and `cobaltupdate` take
// them (`ID=HEX[,ID=HEX...]`, raw little-endian bytes, a VarChar with its
// NUL). Every converter is the inverse of its reader in CobaltRecords.swift,
// and every mapped column is always sent (an absent text as a lone NUL, an
// absent date as 0xFFFF, no alarm as -1), so an update replaces the whole
// mapped part of the row and never leaves a stale value behind; columns the
// Mac has no field for (prefix, middle name, suffix, nickname, profession,
// assistant name, Yomi names, DisplayPhone, LastViewedTabID) are never
// sent and survive on the Palm.
//
// The `limit` functions say what the Mac side may carry so that a round
// trip through the Palm changes nothing: each one writes the record and
// reads it back with the read-side converter, the way ClassicRecords.swift
// limits through its classic record.
//
// The conventions that are not in the layouts come from the Cobalt SDK's
// own PIM sources (reference only, nothing copied): the To Do sample's
// toDoNoDueDate 0xFFFF for a task without a due date; the Date Book
// sample's apptNoAlarm -1; untimed events stored as 00:00 UTC of their day
// (the sample converts an untimed event's times with the UTC zone, not the
// device's) with no time zone name; a repeat end date and the exception
// dates stored at the event's start time; the weekly day mask and the
// monthly "n-th weekday" shifted to the UTC day when the UTC date differs
// from the local one (the sample's ComputeRepeatOnForUTC).

// MARK: - Encoding primitives (little-endian device bytes)

extension CobaltBytes {
    public static func data(uint8 v: UInt8) -> Data { Data([v]) }
    public static func data(int8 v: Int8) -> Data { Data([UInt8(bitPattern: v)]) }
    public static func data(uint16 v: UInt16) -> Data { Data([UInt8(v & 0xFF), UInt8(v >> 8)]) }
    public static func data(uint32 v: UInt32) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8(v >> 24)])
    }
    public static func data(bool v: Bool) -> Data { Data([v ? 1 : 0]) }

    /// A vector column: the elements one after the other, no count.
    public static func data(vector elements: [Data]) -> Data {
        elements.reduce(into: Data()) { $0.append($1) }
    }
}

/// The UTC zone, in which untimed events are stored.
public let cobaltUTC = TimeZone(identifier: "UTC")!

/// The 2-byte Date column of a day; 0xFFFF for none (the To Do sample's
/// toDoNoDueDate, read back as nil by `cobaltDate`).
public func cobaltDateBytes(_ date: PalmDate?) -> Data {
    CobaltBytes.data(uint16: date?.packed ?? PalmDate.none)
}

/// A DateTimeSecs value of an instant: POSIX seconds UTC, clamped to what
/// 32 bits hold short of the "never" marker.
public func cobaltDateTimeSeconds(_ date: Date) -> UInt32 {
    let seconds = date.timeIntervalSince(cobaltDateTimeEpoch).rounded(.down)
    return UInt32(min(max(seconds, 0), Double(cobaltDateTimeNever - 1)))
}

public func cobaltDateTimeBytes(_ date: Date) -> Data {
    CobaltBytes.data(uint32: cobaltDateTimeSeconds(date))
}

/// The instant a calendar day and a time of day name, the inverse of
/// `cobaltDateTimeComponents`: in `zone` (the event's, else the Mac's)
/// when DateTimeSecs are UTC, as the wall clock when they are device local.
/// No time is midnight.
public func cobaltDateTime(_ date: PalmDate, _ time: PalmTime?, in zone: TimeZone?) -> Date {
    var calendar = Calendar(identifier: .gregorian)
    switch cobaltDateTimeInterpretation {
    case .deviceLocalWallClock: calendar.timeZone = cobaltUTC
    case .utc: calendar.timeZone = zone ?? TimeZone.current
    }
    let components = DateComponents(year: date.year, month: date.month, day: date.day,
                                    hour: time?.hour ?? 0, minute: time?.minute ?? 0)
    return calendar.date(from: components) ?? date.foundationDate
}

/// A VarChar: the text as Palm Latin (`PalmText`, what the T|X stores and
/// shows; a character it lacks becomes "?") and the trailing NUL the device
/// keeps, cut so that it fits the column's `maxSize` with the NUL.
public func cobaltStringBytes(_ s: String, maxSize: Int = 0xFFFE) -> Data {
    var bytes = PalmText.bytes(s)
    if bytes.count > maxSize - 1 { bytes = Array(bytes.prefix(max(0, maxSize - 1))) }
    return Data(bytes) + [0]
}

/// The AddressBookAppInfo Country column of a two-letter code ("US" is
/// stored as 0x5553, bytes `53 55`); nil for anything but two ASCII letters.
public func cobaltCountryCodeBytes(_ code: String) -> Data? {
    let chars = Array(code.utf8)
    guard chars.count == 2, chars.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) else { return nil }
    return CobaltBytes.data(uint16: UInt16(chars[0]) << 8 | UInt16(chars[1]))
}

// MARK: - Column values and the tool's text

/// One column of a row to write: the column id and its device bytes.
public struct CobaltColumnValue: Equatable, Sendable {
    public let id: UInt32
    public let bytes: Data

    public init(_ id: UInt32, _ bytes: Data) {
        self.id = id
        self.bytes = bytes
    }
}

/// The COLS word of `cobaltinsert`/`cobaltupdate`: `ID=HEX[,ID=HEX...]` in
/// the order given, `-` for no column.
public func cobaltCommandColumns(_ columns: [CobaltColumnValue]) -> String {
    guard !columns.isEmpty else { return "-" }
    return columns.map { "\($0.id)=\($0.bytes.map { String(format: "%02x", $0) }.joined())" }.joined(separator: ",")
}

/// The CATS word for the engine's one category (an index into
/// `map.appInfo`): the Cobalt id, `-` for Unfiled. On an update `-` leaves
/// the row's categories as they are, so `update: true` renders Unfiled as
/// `0`, the list whose first id is 0 that empties the set (section 8 of
/// the note, confirmed on the T|X 2026-11-28).
public func cobaltCommandCategories(index: Int, map: CobaltCategoryMap, update: Bool = false) -> String {
    let id = map.cobaltId(ofIndex: index)
    if id == CobaltCategory.unfiledId { return update ? "0" : "-" }
    return "\(id)"
}

// MARK: - Converters (Garnet record -> Cobalt columns), section 5 of the note

extension CobaltRecords {
    /// A row with these columns and nothing else, as the read-side
    /// converters take it: what the `limit` functions read back.
    public static func row(_ columns: [CobaltColumnValue], id: UInt32 = 0, categories: [UInt32] = []) -> CobaltRow {
        CobaltRow(rowId: id, categories: categories,
                  columns: Dictionary(columns.map { ($0.id, $0.bytes) }, uniquingKeysWith: { _, b in b }))
    }

    private static func text(_ id: UInt32, _ s: String?, schema: [CobaltColumn]) -> CobaltColumnValue {
        let maxSize = schema.first { $0.id == id }?.maxSize ?? 0x100
        return CobaltColumnValue(id, cobaltStringBytes(s ?? "", maxSize: maxSize))
    }

    // MARK: 5.1 Memo

    /// `MemoText`: the text with its NUL, at most 65534 bytes with it.
    public static func memoColumns(_ memo: PalmMemo) -> [CobaltColumnValue] {
        [text(MemoColumn.text, memo.text, schema: CobaltSchema.memo)]
    }

    // MARK: 5.2 Calendar

    /// The 15 DateBookDBSchema columns of an event (16 with exceptions),
    /// the inverse of `calendarEvent`. `zone` is the zone the event's day
    /// and times are in (the Mac's), named in Timezone 50 as its IANA
    /// identifier; an untimed event is 00:00 UTC of its day with an empty
    /// Timezone. The end is the start's day at the end time, the next day
    /// when the end time is before the start. No alarm is TimeAdvance -1,
    /// unit 0; no repeat is RepeatType 0 with RepeatEndDate "never" and the
    /// other repeat columns 0; RepeatOn is shifted to the UTC day of the
    /// start for weekly and monthly-by-day repeats. The repeat end date
    /// and the exception dates carry the start time. ExceptionsDates is
    /// sent only when there are exceptions. Blobs are not written: the
    /// Garnet time zone blob has no Cobalt counterpart besides column 50.
    public static func calendarColumns(_ event: CalendarEvent, zone: TimeZone) -> [CobaltColumnValue] {
        let schema = CobaltSchema.dateBook
        let untimed = event.time == nil
        let eventZone: TimeZone = untimed ? cobaltUTC : zone
        let start = cobaltDateTime(event.date, event.time?.start, in: eventZone)
        var end = cobaltDateTime(event.date, event.time?.end, in: eventZone)
        if end < start { end = end.addingTimeInterval(86400) }
        let rule = event.repeatRule

        var columns: [CobaltColumnValue] = [
            CobaltColumnValue(DateBookColumn.repeating, CobaltBytes.data(bool: rule != nil)),
            CobaltColumnValue(DateBookColumn.untimed, CobaltBytes.data(bool: untimed)),
            CobaltColumnValue(DateBookColumn.start, cobaltDateTimeBytes(start)),
            CobaltColumnValue(DateBookColumn.end, cobaltDateTimeBytes(end)),
            text(DateBookColumn.timezone, untimed ? "" : zone.identifier, schema: schema),
            CobaltColumnValue(DateBookColumn.alarmAdvance,
                              CobaltBytes.data(int8: event.alarm.map { Int8(clamping: $0.advance) } ?? -1)),
            CobaltColumnValue(DateBookColumn.alarmUnit, CobaltBytes.data(uint8: event.alarm?.unit.rawValue ?? 0)),
            CobaltColumnValue(DateBookColumn.repeatType, CobaltBytes.data(uint8: rule?.type.rawValue ?? 0)),
        ]
        let repeatEnd: UInt32
        if let rule, let endDate = rule.endDate {
            repeatEnd = cobaltDateTimeSeconds(cobaltDateTime(endDate, event.time?.start, in: eventZone))
        } else {
            repeatEnd = cobaltDateTimeNever
        }
        var on = rule?.on ?? 0
        if let rule, !untimed {
            on = shiftedRepeatOn(on, type: rule.type, from: event.date, to: PalmDate(start))
        }
        columns += [
            CobaltColumnValue(DateBookColumn.repeatEnd, CobaltBytes.data(uint32: repeatEnd)),
            CobaltColumnValue(DateBookColumn.repeatFrequency, CobaltBytes.data(uint8: rule?.frequency ?? 0)),
            CobaltColumnValue(DateBookColumn.repeatOn, CobaltBytes.data(uint8: on)),
            CobaltColumnValue(DateBookColumn.repeatStartOfWeek, CobaltBytes.data(uint8: rule?.weekStart ?? 0)),
        ]
        if !event.exceptions.isEmpty {
            let dates = event.exceptions.map { cobaltDateTimeBytes(cobaltDateTime($0, event.time?.start, in: eventZone)) }
            columns.append(CobaltColumnValue(DateBookColumn.exceptions, CobaltBytes.data(vector: dates)))
        }
        columns += [
            text(DateBookColumn.description, event.title, schema: schema),
            text(DateBookColumn.location, event.location, schema: schema),
            text(DateBookColumn.note, event.note, schema: schema),
        ]
        return columns
    }

    /// Days since the epoch of a day, for the shift between the local and
    /// the UTC date of a start.
    private static func dayNumber(_ date: PalmDate) -> Int {
        Int((date.foundationDate.timeIntervalSince1970 / 86400).rounded(.down))
    }

    /// The Palm's DayOfMonth of a day: week (0-3, 4 = the last days)
    /// times 7 plus the weekday, as the monthly-by-day RepeatOn counts.
    private static func dayOfMonth(_ date: PalmDate) -> UInt8 {
        UInt8((date.day - 1) / 7 * 7 + date.weekday)
    }

    /// The RepeatOn byte of a timed repeat moved from the day of its start
    /// in one zone to the day of the same instant in another (the SDK's
    /// ComputeRepeatOnForUTC and its inverse): a weekly mask rotates by the
    /// difference in days, a monthly-by-day rule is recomputed for the new
    /// day keeping "last"; other types are unchanged. `from == to` changes
    /// nothing.
    public static func shiftedRepeatOn(_ on: UInt8, type: CalendarEvent.RepeatType, from: PalmDate, to: PalmDate) -> UInt8 {
        guard from != to else { return on }
        switch type {
        case .weekly:
            var mask = on & 0x7F
            let shift = dayNumber(to) - dayNumber(from)
            if shift > 0 {
                for _ in 0..<shift { mask = (mask & 0x3F) << 1 | (mask & 0x40) >> 6 }
            } else {
                for _ in 0..<(-shift) { mask = (mask & 0x7E) >> 1 | (mask & 0x01) << 6 }
            }
            return mask
        case .monthlyByDay:
            let last = on == dayOfMonth(from) &+ 7
            return dayOfMonth(to) &+ (last ? 7 : 0)
        default:
            return on
        }
    }

    // MARK: 5.3 Tasks

    /// The five ToDoDBSchema columns of a task, the inverse of `task`: no
    /// due date is 0xFFFF, the priority is clamped to 1-5, Completed is
    /// whether the task has a completion date (the date itself, the alarm
    /// and the repeat have no column).
    public static func taskColumns(_ task: PalmTask) -> [CobaltColumnValue] {
        let schema = CobaltSchema.toDo
        return [
            CobaltColumnValue(ToDoColumn.dueDate, cobaltDateBytes(task.dueDate)),
            CobaltColumnValue(ToDoColumn.priority, CobaltBytes.data(int8: Int8(min(max(task.priority, 1), 5)))),
            text(ToDoColumn.description, task.title, schema: schema),
            text(ToDoColumn.note, task.note, schema: schema),
            CobaltColumnValue(ToDoColumn.completed, CobaltBytes.data(bool: task.completedDate != nil)),
        ]
    }

    // MARK: 5.4 Contacts

    /// Where a Garnet phone goes by its label, in order of preference: its
    /// own slot, then the Other slot of the same kind (a second home phone
    /// becomes the other phone, a second AIM name the Jabber one), so that
    /// `phoneSlotOrder` reads it back. Main has no Cobalt slot and goes
    /// where Other goes. A number whose slots are all taken is dropped.
    public static let phoneWriteSlots: [ContactsBuilder.PhoneLabel: [UInt32]] = [
        .home: [AddressColumn.homePhone, AddressColumn.otherPhone],
        .work: [AddressColumn.workPhone, AddressColumn.otherPhone],
        .other: [AddressColumn.otherPhone, AddressColumn.assistantPhone],
        .main: [AddressColumn.otherPhone, AddressColumn.assistantPhone],
        .mobile: [AddressColumn.homeMobile, AddressColumn.workMobile, AddressColumn.otherMobile],
        .fax: [AddressColumn.homeFax, AddressColumn.workFax, AddressColumn.otherFax],
        .email: [AddressColumn.email1, AddressColumn.email2, AddressColumn.email3, AddressColumn.workEmail],
        .pager: [AddressColumn.otherPager],
    ]

    public static let imWriteSlots: [ContactsBuilder.IMLabel: [UInt32]] = [
        .aim: [AddressColumn.aim, AddressColumn.jabber],
        .msn: [AddressColumn.msn, AddressColumn.jabber],
        .yahoo: [AddressColumn.yahoo, AddressColumn.jabber],
        .icq: [AddressColumn.icq, AddressColumn.jabber],
        .other: [AddressColumn.jabber],
    ]

    /// The address groups by label, then the Other group when the label's
    /// own is taken.
    private static let addressWriteGroups: [ContactsBuilder.AddressLabel: [Int]] = [.home: [0, 2], .work: [1, 2], .other: [2]]

    private static let addressGroupColumns: [[UInt32]] = [
        [AddressColumn.homeStreet, AddressColumn.homeCity, AddressColumn.homeState, AddressColumn.homeZip, AddressColumn.homeCountry],
        [AddressColumn.workStreet, AddressColumn.workCity, AddressColumn.workState, AddressColumn.workZip, AddressColumn.workCountry],
        [AddressColumn.otherStreet, AddressColumn.otherCity, AddressColumn.otherState, AddressColumn.otherZip, AddressColumn.otherCountry],
    ]

    private static let garnetPhoneSlots: [Contact.Field] = [.phone1, .phone2, .phone3, .phone4, .phone5, .phone6, .phone7]
    private static let garnetAddressSlots: [[Contact.Field]] = [
        [.address1, .city1, .state1, .zip1, .country1],
        [.address2, .city2, .state2, .zip2, .country2],
        [.address3, .city3, .state3, .zip3, .country3],
    ]

    /// The 47 AddressBookDBSchema columns the Mac maps, the inverse of
    /// `contact`: names, company and title 1:1; phone1-7 placed by label
    /// (`phoneWriteSlots`), the three addresses by label into the home,
    /// work and other groups (a second address of a label takes the other
    /// group when free, else it is dropped), the IM names by service
    /// (`imWriteSlots`), URL, Custom1-4 and Note directly, Birthday from
    /// the birthday (its reminder has no column), Anniversary from the
    /// "Bd01" blob. Custom5-9, the picture and other blobs, the shown-phone
    /// nibble and unknown labels (treated as Other) have no column.
    /// Every one of the 47 is sent, an empty text as a NUL, so an update
    /// clears what the Mac no longer has.
    public static func contactColumns(_ contact: Contact) -> [CobaltColumnValue] {
        let schema = CobaltSchema.address
        var texts: [UInt32: String] = [:]
        texts[AddressColumn.lastName] = contact[.lastName]
        texts[AddressColumn.firstName] = contact[.firstName]
        texts[AddressColumn.company] = contact[.company]
        texts[AddressColumn.title] = contact[.title]

        for (i, field) in garnetPhoneSlots.enumerated() {
            guard let value = contact[field], !value.isEmpty else { continue }
            let label = ContactsBuilder.PhoneLabel(rawValue: contact.phoneLabel(i)) ?? .other
            if let column = phoneWriteSlots[label]?.first(where: { texts[$0] == nil }) { texts[column] = value }
        }

        for (i, fields) in garnetAddressSlots.enumerated() {
            let values = fields.map { contact[$0] }
            guard values.contains(where: { !($0 ?? "").isEmpty }) else { continue }
            let label = ContactsBuilder.AddressLabel(rawValue: contact.addressLabel(i)) ?? .other
            let taken = { (group: Int) in addressGroupColumns[group].contains { texts[$0] != nil } }
            guard let group = addressWriteGroups[label]?.first(where: { !taken($0) }) else { continue }
            for (column, value) in zip(addressGroupColumns[group], values) { texts[column] = value ?? "" }
        }

        for (i, field) in [Contact.Field.im1, .im2].enumerated() {
            guard let value = contact[field], !value.isEmpty else { continue }
            let label = ContactsBuilder.IMLabel(rawValue: contact.imLabel(i)) ?? .other
            if let column = imWriteSlots[label]?.first(where: { texts[$0] == nil }) { texts[column] = value }
        }

        texts[AddressColumn.url] = contact[.website]
        texts[AddressColumn.custom1] = contact[.custom1]
        texts[AddressColumn.custom2] = contact[.custom2]
        texts[AddressColumn.custom3] = contact[.custom3]
        texts[AddressColumn.custom4] = contact[.custom4]
        texts[AddressColumn.note] = contact[.note]

        let textColumns: [UInt32] = [AddressColumn.lastName, AddressColumn.firstName, AddressColumn.company, AddressColumn.title]
            + phoneSlotOrder.map(\.column) + addressGroupColumns.flatMap { $0 } + imSlotOrder.map(\.column)
            + [AddressColumn.url, AddressColumn.custom1, AddressColumn.custom2, AddressColumn.custom3, AddressColumn.custom4,
               AddressColumn.note]
        var columns = textColumns.map { text($0, texts[$0], schema: schema) }
        columns.append(CobaltColumnValue(AddressColumn.birthday, cobaltDateBytes(contact.birthday?.date)))
        columns.append(CobaltColumnValue(AddressColumn.anniversary, cobaltDateBytes(anniversary(of: contact))))
        return columns.sorted { $0.id < $1.id }
    }

    // MARK: Limits (what the Mac side may carry so a round trip is stable)

    /// The memo a Cobalt row holds: Palm Latin text of at most 65533 bytes.
    public static func limit(_ memo: PalmMemo) -> PalmMemo {
        self.memo(row(memoColumns(memo))).record
    }

    /// The event a Cobalt row holds: everything but the blobs (the Garnet
    /// time zone blob included: the row names the zone the event is
    /// written in, `zone`, and the read side builds no blob), title and
    /// location cut to 255 bytes, an alarm advance to 127, texts in Palm
    /// Latin. `zone` is the zone the event is written and read back in.
    public static func limit(_ event: CalendarEvent, zone: TimeZone = .current) -> CalendarEvent {
        guard let converted = calendarEvent(row(calendarColumns(event, zone: zone))) else { return event }
        return converted.record
    }

    /// The task a Cobalt row holds: no alarm, no repeat, no other flags,
    /// the priority 1-5, and a completed task completed on `completedOn`
    /// (the sync day, as `task(_:completedOn:)` reads it back).
    public static func limit(_ task: PalmTask, completedOn: PalmDate = PalmDate(Date(), in: .current)) -> PalmTask {
        self.task(row(taskColumns(task)), completedOn: completedOn).record
    }

    /// The contact a Cobalt row holds: the fields with a column, the phones,
    /// addresses and IM names the slot policy places, in the order the
    /// read side lists them with the labels it gives them (a second home
    /// phone comes back as Other), no custom5-9, no birthday reminder, no
    /// shown phone, the anniversary blob and no other.
    public static func limit(_ contact: Contact) -> Contact {
        self.contact(row(contactColumns(contact))).record
    }
}
