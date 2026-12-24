import CoreFoundation
import Darwin
import Foundation

public enum IOReportUnavailable: Error { case library, symbols, channels, subscription }

/// IOReport is private and only reachable through `dlopen`. The handle is resolved once and shared
/// by the power and frequency samplers; without it, both report unavailable rather than zero.
enum IOReportLibrary {
    typealias CopyChannelsFn = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFMutableDictionary>?
    typealias CreateSubscriptionFn = @convention(c) (
        UnsafeMutableRawPointer?, CFMutableDictionary?, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>?, UInt64, CFTypeRef?
    ) -> Unmanaged<CFTypeRef>?
    typealias CreateSamplesFn = @convention(c) (CFTypeRef?, CFMutableDictionary?, CFTypeRef?) -> Unmanaged<CFDictionary>?
    typealias ChannelStringFn = @convention(c) (CFDictionary?) -> CFString?
    typealias IndexedInt64Fn = @convention(c) (CFDictionary?, Int32) -> Int64
    typealias StateCountFn = @convention(c) (CFDictionary?) -> Int32
    typealias StateNameFn = @convention(c) (CFDictionary?, Int32) -> CFString?

    nonisolated(unsafe) static let channelsKey = "IOReportChannels" as CFString
    nonisolated(unsafe) static let handle: UnsafeMutableRawPointer? = ([
        "/usr/lib/libIOReport.dylib",
        "/System/Library/PrivateFrameworks/IOReport.framework/IOReport",
    ] as [String]).lazy.compactMap { dlopen($0, RTLD_NOW) }.first

    struct Subscription {
        let subscription: CFTypeRef, channels: CFMutableDictionary, createSamples: CreateSamplesFn

        func forEachSampleChannel(_ body: (CFDictionary) -> Void) -> Bool {
            guard let samples = createSamples(subscription, channels, nil)?.takeRetainedValue() else { return false }
            return IOReportLibrary.forEachChannel(in: samples, body)
        }
    }

    struct BaseSymbols {
        let copyChannels: CopyChannelsFn, createSubscription: CreateSubscriptionFn
        let createSamples: CreateSamplesFn, channelName: ChannelStringFn

        func name(of channel: CFDictionary) -> String? { channelName(channel) as String? }
        func copyChannels(inGroup group: String) -> CFMutableDictionary? { copyChannels(group as CFString, nil, 0, 0, 0)?.takeRetainedValue() }

        /// Creates an IOReport subscription and takes ownership of both +1 CoreFoundation outputs.
        func subscribe(to channels: CFMutableDictionary) -> Subscription? {
            var rawSubscribed: Unmanaged<CFMutableDictionary>?
            let rawSubscription = createSubscription(nil, channels, &rawSubscribed, 0, nil)
            let subscribed = rawSubscribed?.takeRetainedValue()
            guard let subscription = rawSubscription?.takeRetainedValue(), let subscribed else { return nil }
            return Subscription(subscription: subscription, channels: subscribed, createSamples: createSamples)
        }
        func subscribe(inGroup group: String) -> Result<Subscription, IOReportUnavailable> {
            guard let channels = copyChannels(inGroup: group) else { return .failure(.channels) }
            return subscribe(to: channels).map(Result.success) ?? .failure(.subscription)
        }
        func subscribe(template: CFMutableDictionary, channels: [NSDictionary]) -> Subscription? {
            let mutableChannels = NSMutableDictionary(dictionary: template as NSDictionary)
            mutableChannels["IOReportChannels"] = NSMutableArray(array: channels)
            return subscribe(to: mutableChannels as CFMutableDictionary)
        }
    }

    static func loadBaseSymbols() throws -> BaseSymbols {
        guard handle != nil else { throw IOReportUnavailable.library }
        return BaseSymbols(
            copyChannels: try requireSymbol("IOReportCopyChannelsInGroup", as: CopyChannelsFn.self),
            createSubscription: try requireSymbol("IOReportCreateSubscription", as: CreateSubscriptionFn.self),
            createSamples: try requireSymbol("IOReportCreateSamples", as: CreateSamplesFn.self),
            channelName: try requireSymbol("IOReportChannelGetChannelName", as: ChannelStringFn.self)
        )
    }

    static func symbol<T>(_ name: String, as type: T.Type) -> T? { handle.flatMap { dlsym($0, name) }.map { unsafeBitCast($0, to: T.self) } }
    static func requireSymbol<T>(_ name: String, as type: T.Type) throws -> T {
        guard let value = symbol(name, as: type) else { throw IOReportUnavailable.symbols }
        return value
    }
    static func string(_ fn: ChannelStringFn?, _ channel: CFDictionary) -> String? { fn?(channel) as String? }

    private static func cfCast<T: AnyObject>(_ raw: UnsafeRawPointer?, typeID: CFTypeID, as _: T.Type) -> T? {
        guard let raw, CFGetTypeID(Unmanaged<CFTypeRef>.fromOpaque(raw).takeUnretainedValue()) == typeID else { return nil }
        return Unmanaged<T>.fromOpaque(raw).takeUnretainedValue()
    }

    static func forEachChannel(in dictionary: CFDictionary, _ body: (CFDictionary) -> Void) -> Bool {
        let raw = CFDictionaryGetValue(dictionary, Unmanaged.passUnretained(channelsKey).toOpaque())
        guard let array = cfCast(raw, typeID: CFArrayGetTypeID(), as: CFArray.self) else { return false }
        let dictTypeID = CFDictionaryGetTypeID(), count = CFArrayGetCount(array)
        for index in 0..<count {
            if let channel = cfCast(CFArrayGetValueAtIndex(array, index), typeID: dictTypeID, as: CFDictionary.self) { body(channel) }
        }
        return true
    }

    /// Strips a leading `DIE_<digits>_` prefix used on multi-die Apple Silicon (Ultra) channels.
    static func stripDiePrefix(_ name: String) -> String {
        guard name.hasPrefix("DIE_") else { return name }
        let digits = name.dropFirst(4).prefix(while: \.isNumber)
        let rest = name.dropFirst(4 + digits.count)
        return !digits.isEmpty && rest.first == "_" ? String(rest.dropFirst()) : name
    }
}
