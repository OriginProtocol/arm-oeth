/* IMPORTANT these are duplicated in `dapp/src/constants/contractAddresses` changes here should
 * also be done there.
 */

const addresses = {};

// Utility addresses
addresses.zero = "0x0000000000000000000000000000000000000000";
addresses.dead = "0x0000000000000000000000000000000000000001";
addresses.ETH = "0xEeeeeEeeeEeEeeEeEeEeeEEEeeeeEeeeeeeeEEeE";

addresses.mainnet = {};

// OETH
addresses.mainnet.OETHProxy = "0x856c4Efb76C1D1AE02e20CEB03A2A6a08b0b8dC3";
addresses.mainnet.OETHVaultProxy = "0x39254033945aa2e4809cc2977e7087bee48bd7ab";

// Tokens
addresses.mainnet.WETH = "0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2";
addresses.mainnet.WOETH = "0xDcEe70654261AF21C44c093C300eD3Bb97b78192";
addresses.mainnet.stETH = "0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84";
addresses.mainnet.wstETH = "0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0";
addresses.mainnet.eETH = "0x35fA164735182de50811E8e2E824cFb9B6118ac2";
addresses.mainnet.weETH = "0xcd5fe23c85820f7b72d0926fc9b05b43e359b7ee";
addresses.mainnet.USDe = "0x4c9EDD5852cd905f086C759E8383e09bff1E68B3";
addresses.mainnet.sUSDe = "0x9D39A5DE30e57443BfF2A8307A4256c8797A3497";
addresses.mainnet.USDC = "0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48";
addresses.mainnet.USDT = "0xdAC17F958D2ee523a2206206994597C13D831ec7";
addresses.mainnet.PYUSD = "0x6c3ea9036406852006290770BEdFcAbA0e23A0e8";
addresses.mainnet.USDG = "0xe343167631d89B6Ffc58B88d6b7fB0228795491D";

addresses.mainnet.OethARM = "0x6bac785889A4127dB0e0CeFEE88E0a9F1Aaf3cC7";
addresses.mainnet.lidoARM = "0x85B78AcA6Deae198fBF201c82DAF6Ca21942acc6";
addresses.mainnet.etherfiARM = "0xfB0A3CF9B019BFd8827443d131b235B3E0FC58d2";
addresses.mainnet.ethenaARM = "0xCEDa2d856238aA0D12f6329de20B9115f07C366d";
addresses.mainnet.ethenaMinting = "0xe3490297a08d6fC8Da46Edb7B6142E4F461b62D3";
addresses.mainnet.usdcARM = "0x9E3A7026E5767F2d7Ff5e83b0ed011005f45a170";
addresses.mainnet.wethARM = "0x68025A4615407993A680102b08a23A61D11C657C";

// Lido
addresses.mainnet.lidoWithdrawalQueue =
  "0x889edc2edab5f40e902b864ad4d7ade8e412f9b1";
addresses.mainnet.lidoExecutionLayerVault =
  "0x388C818CA8B9251b393131C08a736A67ccB19297";
addresses.mainnet.lidoWithdrawalManager =
  "0xB9D7934878B5FB9610B3fE8A5e441e8fad7E293f";

// EtherFi
addresses.mainnet.etherfiWithdrawalQueue =
  "0x7d5706f6ef3F89B3951E23e557CDFBC3239D4E2c";

// AMMs
addresses.mainnet.CurveStEthPool = "0xDC24316b9AE028F1497c275EB9192a3Ea0f67022";
addresses.mainnet.CurveNgStEthPool =
  "0x21e27a5e5513d6e65c4f830167390997aa84843a";
addresses.mainnet.UniswapV3Quoter =
  "0xb27308f9F90D607463bb33eA1BeBb41C27CE5AB6";
addresses.mainnet.UniswapV3stETHWETHPool =
  "0x109830a1AAaD605BbF02a9dFA7B0B92EC2FB7dAa";
addresses.mainnet.FluidDexResolver =
  "0x71783F64719899319B56BdA4F27E1219d9AF9a3d";
addresses.mainnet.FluidWstEthEthPool =
  "0x0B1a513ee24972DAEf112bC777a5610d4325C9e7";

// Base
addresses.base = {};
addresses.base.WETH = "0x4200000000000000000000000000000000000006";
addresses.base.OETHb = "0xDBFeFD2e8460a6Ee4955A68582F85708BAEA60A3";
addresses.base.wOETHb = "0x7FcD174E80f264448ebeE8c88a7C4476AAF58Ea6";
addresses.base.OETHbVault = "0x98a0CbeF61bD2D21435f433bE4CD42B56B38CC93";

// Sonic
addresses.sonic = {};
addresses.sonic.WS = "0x039e2fB66102314Ce7b64Ce5Ce3E5183bc94aD38";
addresses.sonic.WOS = "0x9F0dF7799f6FDAd409300080cfF680f5A23df4b1";
addresses.sonic.OSonicProxy = "0xb1e25689D55734FD3ffFc939c4C3Eb52DFf8A794";

module.exports = addresses;
