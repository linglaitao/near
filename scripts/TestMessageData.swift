import Foundation

// swiftc -parse-as-library ios/Near/MessageData.swift scripts/TestMessageData.swift -o /tmp/test-message-data
@main
enum TestMessageData {
    static func main() {
        for kind in ["line", "bar", "pie"] {
            let raw = #"{"type":"\#(kind)","data":[["Jan",3],["Feb",5]]}"#
            let chart = MessageChart(raw)
            precondition(chart?.kind.rawValue == kind)
            precondition(chart?.points.map(\.value) == [3, 5])
        }
        precondition(MessageChart(#"{"type":"line","data":[["A",-2.5],["B",0]]}"#) != nil)
        precondition(MessageChart(#"{"type":"pie","data":[["A",0],["B",5]]}"#) != nil)
        for raw in [
            "", "{", #"{"type":"line","data":[]}"#,
            #"{"type":"radar","data":[["A",1]]}"#,
            #"{"type":"line","data":[["A",1],["A",2]]}"#,
            #"{"type":"bar","data":[["A",1],["B",true]]}"#,
            #"{"type":"bar","data":[["A","1"]]}"#,
            #"{"type":"line","data":[["A",1e309]]}"#,
            #"{"type":"line","data":[["A",2,"lost"]]}"#,
            #"{"type":"line","data":[[" ",1]]}"#,
            #"{"type":"line","data":[["A",1]],"unknown":"lost"}"#,
            #"{"type":"pie","data":[["A",-1],["B",2]]}"#,
            #"{"type":"pie","data":[["A",0]]}"#
        ] {
            precondition(MessageChart(raw) == nil, raw)
        }
        let data = (1...33).map { "[\"\($0)\",1]" }
        for (kind, limit) in [("bar", 32), ("line", 32), ("pie", 8)] {
            for count in [limit, limit + 1] {
                let rows = data.prefix(count).joined(separator: ",")
                let raw = #"{"type":"\#(kind)","data":[\#(rows)]}"#
                precondition((MessageChart(raw) != nil) == (count == limit))
            }
        }
        let timeline = MessageTimeline(#"{"title":"行程","events":[["早","出发"],["早","换车"]]}"#)
        precondition(timeline?.title == "行程")
        precondition(timeline?.events.map(\.text) == ["出发", "换车"])
        precondition(MessageTimeline(#"{"events":[]}"#) == nil)
        precondition(MessageTimeline(#"{"events":[["早","出发"],["晚"]]}"#) == nil)
        precondition(MessageTimeline(#"{"events":[["早"," "]]}"#) == nil)
        precondition(MessageTimeline(#"{"events":[["早","出发",1]]}"#) == nil)
        print("PASS chart and timeline payloads")
    }
}
