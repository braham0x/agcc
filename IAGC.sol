// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

interface IAGC is IERC20 {
    function minter() external view returns (address);
    function pair() external view returns (address);
    function openTime() external view returns (uint64);
    function mint(address to, uint256 amount) external;
}
