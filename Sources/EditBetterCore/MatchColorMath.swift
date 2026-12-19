import Foundation

public enum MatchColorMath {
  public static let lms: [[Double]] = [[0.3811,0.5783,0.0402],[0.1967,0.7244,0.0782],[0.0241,0.1288,0.8444]]
  public static let axes: [[Double]] = [[1/sqrt(3),1/sqrt(3),1/sqrt(3)],[1/sqrt(6),1/sqrt(6),-2/sqrt(6)],[1/sqrt(2),-1/sqrt(2),0]]
  public static func multiply(_ m: [[Double]],_ v: [Double]) -> [Double] { m.map { row in zip(row,v).reduce(0) { $0+$1.0*$1.1 } } }
  public static let lmsInverse: [[Double]] = inverse(lms)
  public static let axesInverse: [[Double]] = inverse(axes)
  private static func inverse(_ m: [[Double]]) -> [[Double]] {
    let a=m[0][0],b=m[0][1],c=m[0][2],d=m[1][0],e=m[1][1],f=m[1][2],g=m[2][0],h=m[2][1],i=m[2][2]
    let det=a*(e*i-f*h)-b*(d*i-f*g)+c*(d*h-e*g)
    return [[e*i-f*h,c*h-b*i,b*f-c*e],[f*g-d*i,a*i-c*g,c*d-a*f],[d*h-e*g,b*g-a*h,a*e-b*d]].map { $0.map { $0/det } }
  }
  public static func forward(_ rgb: [Double]) -> [Double] { multiply(axes,multiply(lms,rgb).map { log10(max($0,1e-6)) }) }
  public static func inverse(_ lab: [Double],residual: [Double]=[0,0,0]) -> [Double] { multiply(lmsInverse,zip(multiply(axesInverse,lab).map { pow(10,$0) },residual).map(+)) }
  public static func ratios(source: MatchStats,target: MatchStats) -> [Double] {
    zip(source.sd,target.sd).map { s,t in s == 0 ? 1 : min(2,max(0.5,t/s)) }
  }
  public static func transform(_ rgb: [Double],source: MatchStats,target: MatchStats,light: Double=100,color: Double=100,mix: Double=100) -> [Double] {
    guard rgb.count == 3,source.mean.count == 3,source.sd.count == 3,target.mean.count == 3,target.sd.count == 3 else { return rgb }
    let q=multiply(lms,rgb),positive=q.map { max($0,1e-6) },lab=multiply(axes,positive.map(log10)),k=ratios(source:source,target:target)
    let weights=[light/100,color/100,color/100]
    let next=(0..<3).map { lab[$0]+weights[$0]*(target.mean[$0]+k[$0]*(lab[$0]-source.mean[$0])-lab[$0]) }
    let result=inverse(next,residual:zip(q,positive).map(-))
    return zip(rgb,result).map { $0+(mix/100)*($1-$0) }
  }
}
