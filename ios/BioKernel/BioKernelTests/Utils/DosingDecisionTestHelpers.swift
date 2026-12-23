//
//  DosingDecisionTestHelpers.swift
//  BioKernelTests
//
//  Created by Sam King on 4/18/26.
//

import Foundation
@testable import BioKernel

/// LoopKit now declares a `DosingDecision` protocol of its own. Test files that import
/// both modules would see two candidates, so pin the name to ours for the whole test target.
typealias DosingDecision = BioKernel.DosingDecision

extension DosingDecision {
    var tempBasal: Double {
        if case .tempBasal(let units) = self { return units }
        return 0
    }
    var microBolus: Double {
        if case .microBolus(let units) = self { return units }
        return 0
    }
}
