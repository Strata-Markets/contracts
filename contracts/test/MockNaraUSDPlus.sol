// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import "./neutrl/sNUSD.sol";

contract MockNaraUSDPlus is sNUSD {
  constructor(address _naraUSD, address _owner) sNUSD(_naraUSD, _owner) {}
}
