import Foundation

// Sizes, dates, durations, percentages and power as every surface shows them, in the person's locale.
public enum Formats {
    // Memory and disks, which the person sets in whole gibibytes.
    public static func size(_ bytes: UInt64, locale: Locale = .autoupdatingCurrent) -> String {
        Int64(clamping: bytes).formatted(.byteCount(style: .memory).locale(locale))
    }

    // Files and free space, as Finder counts them.
    public static func fileSize(_ bytes: UInt64, locale: Locale = .autoupdatingCurrent) -> String {
        Int64(clamping: bytes).formatted(.byteCount(style: .file).locale(locale))
    }

    // A memory or disk field's text, which `size(parsing:)` reads back to the same whole MB: whole GB without decimals,
    // else two, or up to four where two would read back another size, as 2.001 for 2049 MB.
    public static func sizeField(_ bytes: UInt64) -> String {
        let value = Double(bytes) / Double(UInt64(1) << 30)
        guard value != value.rounded() else { return String(Int(value)) }
        let digits = (2...3).first { size(parsing: String(format: "%.\($0)f", value)) == bytes } ?? 4
        return String(format: "%.\(digits)f", value)
    }

    // Memory or a disk as a person types it: a number of GB, or with GB or MB, rounded to whole MiB.
    public static func size(parsing text: String) -> UInt64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces).uppercased()
        let gibibyte = Double(UInt64(1) << 30)
        let mebibyte = Double(UInt64(1) << 20)
        let units: [(suffix: String, scale: Double)] = [
            ("GIB", gibibyte), ("GB", gibibyte), ("G", gibibyte), ("MIB", mebibyte), ("MB", mebibyte), ("M", mebibyte),
        ]
        var number = trimmed
        var scale = gibibyte
        for unit in units where trimmed.hasSuffix(unit.suffix) {
            number = String(trimmed.dropLast(unit.suffix.count)).trimmingCharacters(in: .whitespaces)
            scale = unit.scale
            break
        }
        guard let value = Double(number), value > 0, value.isFinite else { return nil }
        let mebibytes = (value * scale / mebibyte).rounded()
        guard mebibytes >= 1, mebibytes < Double(UInt64.max >> 21) else { return nil }
        return UInt64(mebibytes) << 20
    }

    // "3 days ago", "yesterday".
    public static func relative(_ date: Date, locale: Locale = .autoupdatingCurrent) -> String {
        date.formatted(Date.RelativeFormatStyle(presentation: .named, locale: locale))
    }

    // A date with its time, where the moment matters.
    public static func precise(
        _ date: Date, locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale, timeZone: timeZone))
    }

    public static func time(
        _ date: Date, locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone))
    }

    public static func duration(_ duration: Duration, locale: Locale = .autoupdatingCurrent) -> String {
        duration.formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(locale))
    }

    // Whole percents: a fraction of 0.347 is 35%.
    public static func percent(_ fraction: Double, locale: Locale = .autoupdatingCurrent) -> String {
        fraction.formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }

    // What a machine's process draws, to a tenth of a watt.
    public static func power(_ watts: Double, locale: Locale = .autoupdatingCurrent) -> String {
        Measurement(value: watts, unit: UnitPower.watts).formatted(
            .measurement(
                width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(1))
            )
            .locale(locale))
    }
}
