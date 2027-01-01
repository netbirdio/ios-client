//
//  WiFiOnDemandPolicy.swift
//  NetBird
//

import Foundation

enum WiFiOnDemandPolicy: String, CaseIterable {
    case always
    case onlyOn
    case exceptOn
    case never
    case doNothing

    var displayName: String {
        switch self {
        case .always: return String(localized: "Always")
        case .onlyOn: return String(localized: "Only On")
        case .exceptOn: return String(localized: "Except On")
        case .never: return String(localized: "Never")
        case .doNothing: return String(localized: "Do Nothing")
        }
    }
}
