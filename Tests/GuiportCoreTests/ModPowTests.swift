import XCTest
import GuiportCore

final class ModPowTests: XCTestCase {
    /// Decodes hex and left-pads with zero bytes: `modPow` always returns
    /// exactly the modulus length, while a short result has no leading zeros.
    private func bytes(_ hex: String, paddedTo count: Int? = nil) -> [UInt8] {
        let digits = Array(hex.dropFirst(2))
        let padded = digits.count % 2 == 0 ? digits : [Character("0")] + digits
        var out = stride(from: 0, to: padded.count, by: 2).compactMap {
            UInt8(String([padded[$0], padded[$0 + 1]]), radix: 16)
        }
        if let count, out.count < count { out = [UInt8](repeating: 0, count: count - out.count) + out }
        return out
    }

    func testKnownAnswers() throws {
        XCTAssertEqual(try modPow(bytes("0x3039"), bytes("0x1a85"), bytes("0x1fffffffffffffff")), bytes("0xd805ac3b98a9c2a", paddedTo: 8))
        XCTAssertEqual(try modPow(bytes("0x0"), bytes("0x3039"), bytes("0x61")), bytes("0x0", paddedTo: 1))
        XCTAssertEqual(try modPow(bytes("0x5"), bytes("0x0"), bytes("0x61")), bytes("0x1", paddedTo: 1))
        XCTAssertEqual(try modPow(bytes("0x3"), bytes("0x75bcd15"), bytes("0x7fffffffffffffffffffffffffffffff")), bytes("0xf56f1c54cb8646808ae46e894e9c322", paddedTo: 16))
        // 1024-bit vector (generated with python3 pow())
        XCTAssertEqual(try modPow(bytes("0xad45f23d3b1a11df587fd2803bab6c398d88348a7eed8d14f06d3fef701966a0c381e88f38c0c8fd8712b8bc076f3787b9d179e06c0fd4f5f8130c4237730edfafbd67f9619699cfe1988ad9f06c144a025b413f8a9a021ea648a7dd06839eb905b6e6e307d4bedc51431193e6c3f3391a2b8f1ff1fd42a29755d4c13a902931"), bytes("0x81f9c1f66c0f3459f79b17aeefba91fc803468b6b610a9f7f9270f4eb8b333a8e5446dd4552b82f6be3edc0a1ef2a4f04be03db0dc2574bdb94067edfe175330a11d459a2f978d8719999e3fa46d6753ec148cb48e73ca47ea90a8f0d66b829e6a8ac4ba05805975ed2f89d94a2f20aaf3c64af775a89294c2cd789a380208a9"), bytes("0xcd447e35b8b6d8fe442e3d437204e52db2221a58008a05a6c4647159c324c9859b810e766ec9d28663ca828dd5f4b3b2e4b06ce60741c7a87ce42c8218072e8c35bf992dc9e9c616612e7696a6cecc1b78e510617311d8a3c2ce6f447ed4d57b1e2feb89414c343c1027c4d1c386bbc4cd613e30d8f16adf91b7584a2265b1f5")), bytes("0x81322cf6cf852c3df445544a876a861e40f6fedfd248a777085c2d0b86f9db17340318fa1e6e3ccaa36cb44cd6ab4a932c6de403f1b6f06457220489f649c9b7da2332959df7da767ea934ebf50fbbaac9bf2e95c44823c4b4332bde13d53969c2d99ef571f7a59560783b091a2a9aa7967d63154b695ca91eff2c0bea4e13b8", paddedTo: 128))
        // 2048-bit vector (generated with python3 pow())
        XCTAssertEqual(try modPow(bytes("0x99901c0475491bc354c56c9a9cc9af4ec9546b439f9d01298a449ebe89d9bf020067dba8589890086a17b9af5b569643d037cdff7c240d4969d495dd81355c53f0e642f43328ad088ded3c9691eb79fa5d5f576cdeb8fc4c7b297d0b0e5e18baf320cd576d14475b349aae908fb5262cc703806984c8199921167d8fcf23cae883333218bd91a1b7f03edca7e2dcaa37f463b337d20b5d59db610487c89da11b62397bc701762741bab9f87ff50592859be3cecb8c497c68a8c24d4244ef7febe8e5b4617589a82b5a702cfa93ea5c4ed8f33418f3d4e7115804f92283868a29678a5aa33b6fe5078c5fe8f8dc3bf364eb8ac8ce8a245e6b33138131c541013d"), bytes("0x4227de213023580ccbd3f5e06bc1538557e54acc62f5680c4fdf8e1a060cea631d3b993f79490eab7f1a355e526eb523b3df44a47467537a4b63e0efb62ac1fea5f09e6345ddb87da81aa40a2b0b8c12f3b37f32870266c44155d7ef28dd37eb2adf559a11cbc2884a5012dc582c18c92f429ce59ff3078fcc1b0c3e1c07724e44c5b4763fe31d0347fc816ac16e2284c10faa4003ba33db73f7ba8e0445d656de3a5db5154ed51212093d26ac512b01f18dd1eed77c96c0084f3dd6415af341ee52bdb6d1020a15d9ed17e3cc0e95ee8d103ed3cc667e971773308cdc6b13ab2e47dc0e959f3a518cfe5cd12d5db79ba2a7ae1f3ac7652ccdf8440407295e42"), bytes("0x8326324dfb695ffb3a1890c78092b4d42b28fef02b9c014ea5ac06d864c2f2e39403560d97dae38d9d643c25fbb230bbd92a4aa2b410d93c4efbc8d60b21fbac78255d6807923986bb968a437d5c8dfc5eda92d864ac5db9d707107e855c384429e821a4c74803e31ba1621582283d15a9ec0806705fca161622bd795fec898fbcfbb050acab1a6bc69d4bd8b3fa7aa7e1fab9d78c7e134f5dfbd3d12c4a3698aa2ca1af6a107b75677f6cbdcc22af58be6521cc3e2434e37af027bc08d6af57da71144896c8da1964b2d2bc815a47c5f0dfb4a5d8a064df7fd63116e1ea24c4f9341c68966baea148beab134da98f1d3099fdf5ab99254ae901e35cd47d380d")), bytes("0x76978e760ed2cf30b7c126284331c28ee2f4ed4d70e33d03ccccefc924a9b8223a3c9eb799d2bd8881789cbb281e65ba98847cf9ba89c2934040b06e064fb38dd4d117d33ef594bb9be15afc2d2cd61f02e650b222db92f0116e6a5d643209b14fcd3cea041a8958d36303b7e415f6051424e869649865676e32c6037eb1708ff6db818b38faf8eefe7b3ce6b0408b0630f97bccb5cba0990ab37a25885db0110806a22e678f95cfe2aeda6940b9e78f1ceeaefc40d9a38ea84fcf1f84744ee9b8e4372e788fbd33b0ece1ad4046b2e9e1ef085feaad8957817a3f441b6aeaaf12a033459834a26f7c71ed95c6bf5c364e4c482f856d2b9787eea76d81b6ae1a", paddedTo: 256))
    }

    func testModulusOneAndInvalidModuli() throws {
        XCTAssertEqual(try modPow(bytes("0x1234"), bytes("0x56"), bytes("0x01")), [0])
        XCTAssertThrowsError(try modPow(bytes("0x2"), bytes("0x3"), []))
        XCTAssertThrowsError(try modPow(bytes("0x2"), bytes("0x3"), bytes("0x00")))
        XCTAssertThrowsError(try modPow(bytes("0x2"), bytes("0x3"), bytes("0x64")), "even")
    }

    func testEmptyInputsAreZero() throws {
        XCTAssertEqual(try modPow([], bytes("0x3"), bytes("0x97")), [0])
        XCTAssertEqual(try modPow(bytes("0x2"), [], bytes("0x97")), [1])
    }

    /// Generated with python3 pow(): every limb boundary, small and full top
    /// bytes, and bases above the modulus.
    func testSizes() throws {
        let rows = [
            ("0xf2a74de4", "0x65269e0d37", "0x53", "0x24"),
            ("0xa6a3a450", "0x120c5c7fd0", "0xff", "0xab"),
            ("0x18892f902b", "0x955d9dc9f8", "0xd23f", "0x69d3"),
            ("0xe80ed90475", "0x3681e74ef5", "0xffff", "0x259d"),
            ("0x6f031600a35a", "0x116b0d549b", "0x099951", "0x03cd13"),
            ("0x17383d9c1724", "0x6c8d116ece", "0xffffff", "0x9413cb"),
            ("0x90c192d3ac94af", "0xf21fb17c23", "0x0f21ddb7", "0x0d7fc4df"),
            ("0xa170b339263059", "0x95a09f76b5", "0xffffffff", "0x8d907020"),
            ("0x95e60af593bd04cf", "0xc658cda14", "0x0ff29d0da9", "0x00bbad95c7"),
            ("0x3898d190f9ebdacc", "0x8e0becd7b0", "0xffffffffff", "0xc5bcfe4edb"),
            ("0x24ed6b4cb2424a23d596", "0x1e8a6a63ec", "0x2217bedbc496cb", "0x0bf230a4f46f1f"),
            ("0x8f6d4ef8aa3892276658", "0xaed0eda82f", "0xffffffffffffff", "0x585af8c336464a"),
            ("0xa38fd5923a736994e3bf91", "0x5f301850c5", "0x1a61dbe22e44158b", "0x0ce267db1901dad7"),
            ("0xb64ce48c38fb2918f135d2", "0x901012f037", "0xffffffffffffffff", "0x34cd227297c636af"),
            ("0x881ed162ae2eb1547f150524", "0xc66d76b07e", "0x349e7769b10f4205b5", "0x17528e2a7551e87f12"),
            ("0x95e761d17731af10506bf2ef", "0x74ec66a787", "0xffffffffffffffffff", "0xe1c62f7d876c493580"),
            ("0xc7a2eab2f14c942e05319acb5c7427", "0x143e7d1bfb", "0x3f98e2774cbd87ad5c90a959", "0x0a8ca8d263f0579c0852eec9"),
            ("0x7ebff2867347214cdd2055930d6eaf", "0x57e00902c7", "0xffffffffffffffffffffffff", "0x130dc40831e55539067c861a"),
            ("0x6b0a18830e07bc1e398f1012bd4acefaecbd38", "0xc12a3af4d4", "0x9be4bcfc49b64a0872e6cc3ababced21", "0x18090276035afd37bd4b5a6f6c0fd519"),
            ("0x6bf46c7d2caf82eeeacbe226e875555790f82e", "0xf60a097c97", "0xffffffffffffffffffffffffffffffff", "0x71f2d69b5a705c9cb68e79d3d6f3cd09"),
            ("0x74c9cc011cdd9474031b7f26144b98289fcd59a54a7bb1fee08f571242425051c1cc", "0xd7119a72d1", "0xd17f9ae01f5057ca02135e92b1d3f28ede0d7ac3baea9e13deef86ab1031d1", "0x7273212a68366e6a565acc3d1aac4d7ab3c2c7e628e681bb3611fe6519a846"),
            ("0xbb2d0f88080b10a3d6b2aa05e11ab2715945795e8229451abd81f1d69ed617f5e837", "0x4fb394fb36", "0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", "0x01dbe045c25c598070e750c7d2c369c9e025e9667aec8b97f348ed1fddbc38"),
            ("0x9c6539382b0537e65affb2297631a992f0ce583505c6af0758d5563dab2cd31ee3151288", "0x7e1df9fd78", "0x62b774eb5248db40af72158370d269a9a5ae658f33fe3b890b93f448b3a5aa3c81", "0x29c7512e7c56bde31a7400c8a5c31db918876e3d4ebd4659d7e18a64491cb80708"),
            ("0x6415479c65dc9f503f63af83bd0561e6211c70cf49952399c4aaeac137dc76fb0f17a300", "0xdfeab477d2", "0xffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", "0x03f6a9c04f545b9328b21785b61a8039fc5f380a6d87882d791e87ba15059a2a69"),
        ]
        for (base, exponent, modulus, expected) in rows {
            XCTAssertEqual(try modPow(bytes(base), bytes(exponent), bytes(modulus)), bytes(expected), modulus)
        }
    }
}
