//
//  CellularOnDemandPolicy.swift
//  NetBird
//

import Foundation

enum CellularOnDemandPolicy: String, CaseIterable {
    case always
    case never
    case doNothing

    var displayName: String {
        switch self {
        case .always: return String(localized: "Always")
        case .never: return String(localized: "Never")
        case .doNothing: return String(localized: "Do Nothing")
        }
    }
}
