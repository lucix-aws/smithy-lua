$version: "2.0"

namespace com.example.numerics

@aws.api#service(sdkId: "TestNumerics")
@aws.protocols#awsJson1_0
service TestNumericsService {
    version: "2024-01-01"
    operations: [
        PutNumbers
    ]
}

operation PutNumbers {
    input := {
        byteValue: Byte
        shortValue: Short
        bigIntegerValue: BigInteger
        bigDecimalValue: BigDecimal
        bigDecimals: BigDecimalList
        bigIntegers: BigIntegerMap
        nested: Nested
    }
    output := {
        bigIntegerValue: BigInteger
        bigDecimalValue: BigDecimal
    }
}

structure Nested {
    bigIntegerValue: BigInteger
    bigDecimalValue: BigDecimal
}

list BigDecimalList {
    member: BigDecimal
}

map BigIntegerMap {
    key: String
    value: BigInteger
}
