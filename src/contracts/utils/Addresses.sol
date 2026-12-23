// SPDX-License-Identifier: MIT
pragma solidity ^0.8.36;

library Common {
    address public constant ZERO = address(0);
}

library Mainnet {
    // Governance, Multisig and EOAs
    address public constant TIMELOCK = 0x35918cDE7233F2dD33fA41ae3Cb6aE0e42E0e69F;
    address public constant GOVERNANCE = 0x1D3Fbd4d129Ddd2372EA85c5Fa00b2682081c9EC;
    address public constant TREASURY_LP = 0x6E3fddab68Bf1EBaf9daCF9F7907c7Bc0951D1dc;
    address public constant MULTISIG_2_OF_8 = 0x4FF1b9D9ba8558F5EAfCec096318eA0d8b541971;
    address public constant MULTISIG_5_OF_8 = 0xbe2AB3d3d8F6a32b96414ebbd865dBD276d3d899;
    address public constant BUYBACK_OPERATOR = 0xBB077E716A5f1F1B63ed5244eBFf5214E50fec8c;
    address public constant ARM_TALOS_RELAYER = 0x739212d5bAfE6AAC8Be49a60B7d003bD41DBf38b;

    // ETH - Tokens
    address public constant OETH = 0x856c4Efb76C1D1AE02e20CEB03A2A6a08b0b8dC3;
    address public constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address public constant WBTC = 0x2260FAC5E5542a773Aa44fBCfeDf7C193bc2C599;
    address public constant CBBTC = 0xcbB7C0000aB88B473b1f5aFd9ef808440eed33Bf;
    address public constant EETH = 0x35fA164735182de50811E8e2E824cFb9B6118ac2;
    address public constant RETH = 0xae78736Cd615f374D3085123A210448E74Fc6393;
    address public constant WEETH = 0xCd5fE23C85820F7B72D0926FC9b05b43E359b7ee;
    address public constant STETH = 0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84;
    address public constant WOETH = 0xDcEe70654261AF21C44c093C300eD3Bb97b78192;
    address public constant WSTETH = 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0;
    // USD - Tokens
    address public constant OUSD = 0x2A8e1E676Ec238d8A992307B495b45B3fEAa5e86;
    address public constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address public constant USDG = 0xe343167631d89B6Ffc58B88d6b7fB0228795491D;
    address public constant USDE = 0x4c9EDD5852cd905f086C759E8383e09bff1E68B3;
    address public constant IUSD = 0x48f9e38f3070AD8945DFEae3FA70987722E3D89c;
    address public constant SUSDE = 0x9D39A5DE30e57443BfF2A8307A4256c8797A3497;
    address public constant SIUSD = 0xDBDC1Ef57537E34680B898E1FEBD3D68c7389bCB;
    address public constant PYUSD = 0x6c3ea9036406852006290770BEdFcAbA0e23A0e8;
    address public constant MF_ONE = 0x238a700eD6165261Cf8b2e544ba797BC11e466Ba;
    address public constant WFALCONX = 0x4614F7A56A3Eb83b2Ff9fA4B4b9575B28Fb68644;
    address public constant PST = 0x22aE3D9a738471f405169Af055d31c687087d4c7;
    address public constant PRIME = 0x19ebb35279A16207Ec4ba82799CC64715065F7F6;
    // Tokens
    address public constant MORPHO = 0x58D97B57BB95320F9a05dC918Aef65434969c2B2;
    address public constant MORPHO_BLUE = 0xBBBBBbbBBb9cC5e90e3b3Af64bdAF62C37EEFFCb;

    // Morpho Vaults
    address public constant MORPHO_WETH_VAULT = 0x3Dfe70B05657949A5dB340754aD664810ac63b21;

    // Origin
    address public constant OETH_VAULT = 0x39254033945AA2E4809Cc2977E7087BEE48bd7Ab;
    address public constant FEE_SPLITTER = 0xbbE561181D831e2a0fAd54C2c27F159a20B60464;

    // Lido
    address public constant LIDO_WITHDRAWAL = 0x889edC2eDab5f40e902b864aD4d7AdE8E412F9B1;

    // EtherFi
    address public constant ETHERFI_WITHDRAWAL = 0x308861A430be4cce5502d0A12724771Fc6DaF216;
    address public constant ETHERFI_LIQUIDITY_POOL = 0x308861A430be4cce5502d0A12724771Fc6DaF216;
    address public constant ETHERFI_WITHDRAWAL_NFT = 0x7d5706f6ef3F89B3951E23e557CDFBC3239D4E2c;

    // Merkle Distributor
    address public constant MERKLE_DISTRIBUTOR = 0x3Ef3D8bA38EBe18DB133cEc108f4D14CE00Dd9Ae;

    // Ethena
    address public constant ETHENA_MINTING = 0xe3490297a08d6fC8Da46Edb7B6142E4F461b62D3;

    // Paxos
    // Placeholder Paxos deposit address the Stables ARM adapters redeem to.
    // TODO: replace with the real Paxos deposit address once Paxos provides it.
    address public constant PAXOS_RECIPIENT = 0x000000000000000000000000000000000000dEaD;
}

library Base {
    // Governance, Multisig and EOAs
    address public constant TIMELOCK = 0xf817cb3092179083c48c014688D98B72fB61464f;
    address public constant MULTISIG_2_OF_8 = 0x4FF1b9D9ba8558F5EAfCec096318eA0d8b541971;
    address public constant MULTISIG_5_OF_8 = 0x92A19381444A001d62cE67BaFF066fA1111d7202;
    // Fee Safe that hosts the BaseFeeBridgeModule from origin-dollar.
    // The FeeSplitter only exists on Ethereum: never use its address as a fee collector on Base.
    address public constant BUYBACK_OPERATOR = 0xBB077E716A5f1F1B63ed5244eBFf5214E50fec8c;
    address public constant ARM_TALOS_RELAYER = 0x739212d5bAfE6AAC8Be49a60B7d003bD41DBf38b;

    // Tokens
    address public constant WETH = 0x4200000000000000000000000000000000000006;
    address public constant OETHB = 0xDBFeFD2e8460a6Ee4955A68582F85708BAEA60A3;
    address public constant WOETHB = 0x7FcD174E80f264448ebeE8c88a7C4476AAF58Ea6;

    // Origin
    address public constant OETHB_VAULT = 0x98a0CbeF61bD2D21435f433bE4CD42B56B38CC93;
}

library Holesky {
    // Multisig and EOAs
    address public constant INITIAL_DEPLOYER = 0x1b94CA50D3Ad9f8368851F8526132272d1a5028C;
    address public constant RELAYER = 0x3C6B0c7835a2E2E0A45889F64DcE4ee14c1D5CB4;

    // Tokens
    address public constant OETH = 0xB1876706d2402d300bf263F9e53335CEFc53d9Cb;
    address public constant WETH = 0x94373a4919B3240D86eA41593D5eBa789FEF3848;

    // Contracts
    address public constant OETH_VAULT = 0x19d2bAaBA949eFfa163bFB9efB53ed8701aA5dD9;
    address public constant OETH_ARM = 0x8c7a302e208885ee4658E7422f9E259364cC993b;
}
