import AppCore
import Foundation

@testable import EarmarkIntelligence

/// A lecture about ZeRO (the Zero Redundancy Optimizer) written for these tests. It never says who proposed it, so a "who
/// proposed this" question is not answered by the transcript. Stage numbers, GPU counts and timings are planted facts.
enum ZeroLecture {
    static let raw: [(TimeInterval, String)] = [
        (0, "Welcome back. Today is about training models that are too big for one GPU, and in particular a technique called the Zero Redundancy Optimizer, ZeRO for short."),
        (35, "Start with plain data parallelism. Every GPU keeps a full copy of the parameters, the gradients and the optimizer states. With eight GPUs you store everything eight times."),
        (80, "That is the memory redundancy. Adding GPUs gives you more throughput but it does not let you train a bigger model, because each GPU still needs room for the whole model."),
        (130, "For a seven billion parameter model with the Adam optimizer, the optimizer states are the biggest part, roughly twelve bytes per parameter, compared to two bytes for the half precision weights and two for the gradients."),
        (190, "ZeRO removes the redundancy by partitioning. Stage one partitions only the optimizer states across the GPUs. Each GPU updates just its own slice of the parameters."),
        (250, "Stage two also partitions the gradients. After the backward pass each GPU keeps only the gradients for the slice it is responsible for, using a reduce scatter instead of an all reduce."),
        (310, "Stage three also partitions the parameters themselves. During the forward pass the needed layer is gathered from the other GPUs, used, and then discarded, so it is never held in memory for long."),
        (375, "The trade-off is communication. Stage three needs about one and a half times the communication volume of plain data parallelism, so a fast interconnect matters."),
        (440, "In the lab on Thursday you will run stage two on four GPUs and compare peak memory against the baseline. The report is due the following Monday."),
        (500, "Questions about the lab should go to the course forum, not by email. That is all for today."),
    ]

    static var lines: [TranscriptLine] { raw.map { TranscriptLine(start: $0.0, end: $0.0 + 30, speaker: nil, text: $0.1) } }
}
