// Sends a debugging request to the running Spaces Memory, e.g.
//   swift Tools/debug.swift dump-mission-control /tmp/mc.txt
import Foundation
let request = CommandLine.arguments.dropFirst().joined(separator: " ")
DistributedNotificationCenter.default().postNotificationName(.init("local.spaces-memory.debug"), object: request,
                                                             userInfo: nil, deliverImmediately: true)
