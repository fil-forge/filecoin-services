// SPDX-License-Identifier: Apache-2.0 OR MIT
pragma solidity 0.8.37;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Cids} from "@pdp/Cids.sol";
import {PDPListener} from "@pdp/PDPVerifier.sol";
import {FilecoinPayV1} from "@fws-payments/FilecoinPayV1.sol";
import {FilecoinWarmStorageServiceFixture} from "./helpers/FilecoinWarmStorageServiceFixture.sol";
import {FWSSStorageTermsModule} from "../src/modules/FWSSStorageTermsModule.sol";
import {StorageTerms} from "../src/lib/StorageTerms.sol";
import {PriceList} from "../src/lib/PriceList.sol";
import {DataSetInfoView} from "../src/lib/FWSSViewTypes.sol";
import {Errors} from "../src/Errors.sol";
import {DATA_SET_INFO_SLOT} from "../src/lib/FilecoinWarmStorageServiceLayout.sol";
import {
    ADD_PIECES_BASE_FEE,
    ADD_PIECES_PER_PIECE_FEE,
    CREATE_DATA_SET_FEE,
    DATASET_FEE_PER_EPOCH,
    DATASET_FEE_PER_MONTH,
    DEFAULT_LOCKUP_PERIOD,
    EPOCHS_PER_MONTH,
    LIFECYCLE_RESERVE_TARGET,
    REPLENISH_THRESHOLD,
    SCHEDULE_PIECE_REMOVALS_FEE,
    STORAGE_PRICE_PER_TIB_PER_MONTH,
    TERMINATE_FEE,
    TIB_IN_BYTES
} from "../src/lib/PriceListUSDFC.sol";

contract ZeroPieceFeesSixDecimalToken is ERC20 {
    constructor() ERC20("Six Decimal USD", "SDUSD") {
        _mint(msg.sender, 1_000_000e6);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

/// @notice Forge build of FWSS v1.7.0: the add-pieces and piece-removal fees are zero. The create fee, the data set
/// fee in the rail rate, the termination fee and the lifecycle reserve are as upstream.
contract ZeroPieceFeesTest is FilecoinWarmStorageServiceFixture {
    uint256 constant PIECE_HEIGHT = 30; // 2^30 leaves: 32 GiB padded
    uint256 constant PIECE_LEAVES = 1 << PIECE_HEIGHT;
    uint256 constant BATCH = 5;

    // The upstream v1.7.0 removal fee, used to seed the state of data sets that scheduled removals under upstream fees.
    uint256 constant UPSTREAM_SCHEDULE_PIECE_REMOVALS_FEE = 7e15;

    struct Run {
        IERC20 token;
        uint8 decimals;
        uint256 price;
        address payer;
        uint256 dataSetId;
        uint256 railId;
        address payee;
    }

    struct Live {
        uint256 dataSetId;
        uint256 railId;
        address payee;
        uint256 deadline;
    }

    function test_onlyPieceFeesAreZero() public view {
        PriceList memory list = pdpServiceWithPayments.getPriceList();
        assertEq(list.fees.addPiecesBaseFee, 0);
        assertEq(list.fees.addPiecesPerPieceFee, 0);
        assertEq(list.fees.schedulePieceRemovalsFee, 0);
        assertEq(list.fees.createDataSetFee, 25e15, "upstream create fee");
        assertEq(list.fees.terminateFee, 6e15, "upstream termination fee");
        assertEq(list.rates.datasetFeePerMonth, 12e16, "upstream data set fee");
        assertEq(list.rates.storagePerTibPerMonth, 25e17, "upstream storage price");
        assertEq(list.lockups.lifecycleReserveTarget, 5e17, "upstream reserve");
        assertEq(list.lockups.replenishThreshold, 25e15, "upstream replenish threshold");
        assertEq(ADD_PIECES_BASE_FEE + ADD_PIECES_PER_PIECE_FEE + SCHEDULE_PIECE_REMOVALS_FEE, 0);
    }

    function test_usdfcLifecycle_piecesFree_otherFeesCharged() public {
        _lifecycle(mockUSDFC, bytes32(0), 18, STORAGE_PRICE_PER_TIB_PER_MONTH, 10e18);
    }

    function test_sixDecimalTermsLifecycle_piecesFree_otherFeesCharged() public {
        (IERC20 token, bytes32 termsId) = _sixDecimalTerms();
        _lifecycle(token, termsId, 6, 2_500_000, 10e6);
    }

    // The creation check reserves rate allowance for the data set fee on top of the payer's current usage.
    function test_creationRejectsRateAllowanceBelowUsagePlusDataSetFee() public {
        address payer = makeAddr("allowanceBelowUsagePayer");
        _fund(mockUSDFC, payer, 100e18, 100e18, 100e18);
        Live memory l = _createWithPieces(payer);
        uint256 usage = payments.getRail(l.railId).paymentRate;
        assertGt(DATASET_FEE_PER_EPOCH, 0);

        vm.prank(payer);
        payments.setOperatorApproval(
            mockUSDFC,
            address(pdpServiceWithPayments),
            true,
            usage + DATASET_FEE_PER_EPOCH - 1,
            100e18,
            DEFAULT_LOCKUP_PERIOD
        );
        bytes memory payload = _createPayload(payer, bytes32(0));
        makeSignaturePass(payer);
        vm.prank(sp1);
        vm.expectRevert(
            abi.encodeWithSelector(
                Errors.InsufficientRateAllowance.selector,
                payer,
                address(pdpServiceWithPayments),
                usage + DATASET_FEE_PER_EPOCH - 1,
                usage,
                DATASET_FEE_PER_EPOCH
            )
        );
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), payload);

        vm.prank(payer);
        payments.setOperatorApproval(
            mockUSDFC,
            address(pdpServiceWithPayments),
            true,
            usage + DATASET_FEE_PER_EPOCH,
            100e18,
            DEFAULT_LOCKUP_PERIOD
        );
        makeSignaturePass(payer);
        vm.prank(sp1);
        mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), payload);
    }

    // A data set terminated before any piece is added still pays its pending create fee.
    function testFuzz_pendingCreateFee_flushedAtTermination(bool consent) public {
        address payer = makeAddr("terminateBeforeAddPayer");
        _fund(mockUSDFC, payer, 100e18, 100e18, 100e18);
        makeSignaturePass(payer);
        vm.prank(sp1);
        uint256 dataSetId = mockPDPVerifier.createDataSet(
            PDPListener(address(pdpServiceWithPayments)), _createPayload(payer, bytes32(0))
        );
        uint256 railId = pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId;
        address payee = payments.getRail(railId).to;
        assertEq(pdpServiceWithPayments.getDataSet(dataSetId).pendingOneTimePayments, CREATE_DATA_SET_FEE);
        uint256 payeeFunds = _funds(mockUSDFC, payee);

        if (consent) {
            makeSignaturePass(payer);
            vm.prank(sp1);
            pdpServiceWithPayments.terminateService(dataSetId, abi.encode(FAKE_SIGNATURE));
        } else {
            vm.prank(payer);
            pdpServiceWithPayments.terminateService(dataSetId);
        }

        uint256 paid = CREATE_DATA_SET_FEE + (consent ? TERMINATE_FEE : 0);
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        FilecoinPayV1.RailView memory rail = payments.getRail(railId);
        assertEq(info.pendingOneTimePayments, 0, "pending fees flushed");
        assertEq(info.lifecycleReserveBalance, consent ? 0 : LIFECYCLE_RESERVE_TARGET - CREATE_DATA_SET_FEE);
        assertEq(rail.lockupFixed, info.lifecycleReserveBalance, "lockupFixed mirrors");
        assertEq(rail.paymentRate, 0, "an empty data set streams nothing");
        assertEq(_funds(mockUSDFC, payee) - payeeFunds, _netOfNetworkFee(paid), "payee gets the pending fees");
    }

    // Data sets that drained their reserve under upstream add-pieces and removal fees keep that state. The tests below
    // seed it: a fresh data set cannot drain its reserve in this build, because only the create fee leaves it before
    // termination.

    function test_preexistingLowReserve_replenishedOnNextAdd() public {
        _lowReserveReplenishedOnNextAdd(mockUSDFC, bytes32(0), 18, STORAGE_PRICE_PER_TIB_PER_MONTH);
    }

    // The trigger and the top-up target are scaled to the token's decimals.
    function test_sixDecimalPreexistingLowReserve_replenishedOnNextAdd() public {
        (IERC20 token, bytes32 termsId) = _sixDecimalTerms();
        _lowReserveReplenishedOnNextAdd(token, termsId, 6, 2_500_000);
    }

    function test_preexistingLowReserve_removalRevertsWhenPayerCannotReplenish() public {
        address payer = makeAddr("unfundedLowReservePayer");
        _fund(mockUSDFC, payer, 100e18, 100e18, 100e18);
        Live memory l = _createWithPieces(payer);
        _seedFeeState(l.dataSetId, 0, REPLENISH_THRESHOLD - 1);
        (,, uint256 available,) = payments.getAccountInfoIfSettled(mockUSDFC, payer);
        vm.prank(payer);
        payments.withdraw(mockUSDFC, available);

        uint256[] memory pieceIds = new uint256[](1);
        makeSignaturePass(payer);
        vm.expectRevert("invariant failure: insufficient funds to cover lockup after function execution");
        mockPDPVerifier.piecesScheduledRemove(
            l.dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );
    }

    // A removal fee left pending by an upstream build is paid with the removal, and the removal is consumed in the
    // same call so the following period does not reprice again.
    function test_preexistingPendingRemovalFee_settledWithTheRemoval() public {
        address payer = makeAddr("preexistingRemovalPayer");
        _fund(mockUSDFC, payer, 100e18, 100e18, 100e18);
        Live memory l = _createWithPieces(payer);

        uint256[] memory pieceIds = new uint256[](1);
        pieceIds[0] = 2;
        makeSignaturePass(payer);
        mockPDPVerifier.piecesScheduledRemove(
            l.dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );
        uint256 reserve = pdpServiceWithPayments.getDataSet(l.dataSetId).lifecycleReserveBalance;
        _seedFeeState(l.dataSetId, UPSTREAM_SCHEDULE_PIECE_REMOVALS_FEE, reserve);
        uint256 payeeFunds = _funds(mockUSDFC, l.payee);

        mockPDPVerifier.setDataSetLeafCount(l.dataSetId, (BATCH - 1) * PIECE_LEAVES);
        _proveAndAdvance(l, (BATCH - 1) * PIECE_LEAVES);
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(l.dataSetId);
        assertEq(info.pendingOneTimePayments, 0, "pending fee flushed");
        assertEq(info.lifecycleReserveBalance, reserve - UPSTREAM_SCHEDULE_PIECE_REMOVALS_FEE);
        assertEq(payments.getRail(l.railId).lockupFixed, info.lifecycleReserveBalance, "lockupFixed mirrors");
        assertEq(_funds(mockUSDFC, l.payee) - payeeFunds, _netOfNetworkFee(UPSTREAM_SCHEDULE_PIECE_REMOVALS_FEE));
        assertEq(
            payments.getRail(l.railId).paymentRate,
            _rate((BATCH - 1) * PIECE_LEAVES, STORAGE_PRICE_PER_TIB_PER_MONTH, 18),
            "the removal reprices"
        );

        vm.expectCall(address(payments), abi.encodeWithSelector(FilecoinPayV1.modifyRailPayment.selector), 0);
        _proveAndAdvance(l, (BATCH - 1) * PIECE_LEAVES);
    }

    // After a payer-initiated termination the reserve is no longer replenished; upstream removal fees left pending
    // above the reserve are paid up to the reserve.
    function test_preexistingPendingAboveReserve_clampedAfterTermination() public {
        address payer = makeAddr("clampPayer");
        _fund(mockUSDFC, payer, 100e18, 100e18, 100e18);
        Live memory l = _createWithPieces(payer);
        vm.roll(vm.getBlockNumber() + 1);
        vm.prank(payer);
        pdpServiceWithPayments.terminateService(l.dataSetId);

        uint256[] memory pieceIds = new uint256[](1);
        makeSignaturePass(payer);
        mockPDPVerifier.piecesScheduledRemove(
            l.dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );
        uint256 reserve = pdpServiceWithPayments.getDataSet(l.dataSetId).lifecycleReserveBalance;
        assertEq(reserve, LIFECYCLE_RESERVE_TARGET - CREATE_DATA_SET_FEE);
        _seedFeeState(l.dataSetId, reserve + 1, reserve);
        uint256 payeeFunds = _funds(mockUSDFC, l.payee);

        (uint64 maxPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        mockPDPVerifier.nextProvingPeriod(
            PDPListener(address(pdpServiceWithPayments)),
            l.dataSetId,
            l.deadline + maxPeriod - challengeWindow / 2,
            BATCH * PIECE_LEAVES,
            ""
        );

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(l.dataSetId);
        assertEq(info.pendingOneTimePayments, 0, "pending flushed");
        assertEq(info.lifecycleReserveBalance, 0, "reserve clamped to zero");
        assertEq(payments.getRail(l.railId).lockupFixed, 0, "lockupFixed mirrors");
        assertEq(_funds(mockUSDFC, l.payee) - payeeFunds, _netOfNetworkFee(reserve), "payee gets the whole reserve");
    }

    // -------------------------------------------------------------------------

    function _lifecycle(IERC20 token, bytes32 termsId, uint8 decimals, uint256 price, uint256 deposit) internal {
        Run memory r;
        r.token = token;
        r.decimals = decimals;
        r.price = price;
        r.payer = makeAddr("lifecyclePayer");
        _fund(token, r.payer, deposit, deposit, deposit);
        uint256 reserve = _scale(LIFECYCLE_RESERVE_TARGET, decimals);
        uint256 createFee = _scale(CREATE_DATA_SET_FEE, decimals);
        uint256 terminateFee = _scale(TERMINATE_FEE, decimals);

        // Create: the create fee is pending and the full reserve is locked
        makeSignaturePass(r.payer);
        vm.prank(sp1);
        r.dataSetId = mockPDPVerifier.createDataSet(
            PDPListener(address(pdpServiceWithPayments)), _createPayload(r.payer, termsId)
        );
        r.railId = pdpServiceWithPayments.getDataSet(r.dataSetId).pdpRailId;
        r.payee = payments.getRail(r.railId).to;
        uint256 payeeFunds = _funds(token, r.payee);
        _assertFeeState(r, createFee, reserve, "create");
        assertEq(payments.getRail(r.railId).paymentRate, 0, "empty data set streams nothing");

        // Add a multi-piece batch: the create fee is paid, the pieces are free
        Cids.Cid[] memory pieces = new Cids.Cid[](BATCH);
        for (uint256 i = 0; i < BATCH; i++) {
            pieces[i] = Cids.CommPv2FromDigest(0, uint8(PIECE_HEIGHT), keccak256(abi.encode("piece-fees", i)));
        }
        makeSignaturePass(r.payer);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            r.dataSetId,
            0,
            pieces,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );
        reserve -= createFee;
        _assertFeeState(r, 0, reserve, "add pieces");
        assertEq(_funds(token, r.payee) - payeeFunds, _netOfNetworkFee(createFee), "add pieces: only the create fee");
        payeeFunds = _funds(token, r.payee);
        uint256 rate = payments.getRail(r.railId).paymentRate;
        assertEq(rate, _rate(BATCH * PIECE_LEAVES, price, decimals), "add pieces: size x price plus data set fee");
        assertGt(rate, _rateWithoutDataSetFee(BATCH * PIECE_LEAVES, price), "add pieces: data set fee in the rate");

        // Start proving, then schedule the removal of two pieces in one call
        (uint64 maxPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        uint256 deadline = block.number + maxPeriod;
        _nextProvingPeriod(r.dataSetId, deadline - challengeWindow / 2, BATCH * PIECE_LEAVES);
        _assertFeeState(r, 0, reserve, "first proving period");

        uint256[] memory pieceIds = new uint256[](2);
        pieceIds[0] = 1;
        pieceIds[1] = 3;
        makeSignaturePass(r.payer);
        mockPDPVerifier.piecesScheduledRemove(
            r.dataSetId, pieceIds, address(pdpServiceWithPayments), abi.encode(FAKE_SIGNATURE)
        );
        _assertFeeState(r, 0, reserve, "schedule removals");

        // Prove the period, then roll into the next one, which processes the removals
        vm.roll(deadline - challengeWindow / 2);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(r.dataSetId, BATCH * PIECE_LEAVES, 12345, 5);
        vm.roll(deadline + 1);
        mockPDPVerifier.setDataSetLeafCount(r.dataSetId, (BATCH - 2) * PIECE_LEAVES);
        _nextProvingPeriod(r.dataSetId, deadline + maxPeriod - challengeWindow / 2, (BATCH - 2) * PIECE_LEAVES);
        _assertFeeState(r, 0, reserve, "next proving period");
        assertEq(_funds(token, r.payee), payeeFunds, "removal: no payment to the payee");
        assertEq(
            payments.getRail(r.railId).paymentRate,
            _rate((BATCH - 2) * PIECE_LEAVES, price, decimals),
            "removal: size x price plus data set fee"
        );

        // Settle: the payee receives the streamed payments and nothing else
        (, uint256 payerFundsBefore,,) = payments.getAccountInfoIfSettled(token, r.payer);
        (uint256 settled, uint256 netPayee,,,,) = payments.settleRail(r.railId, block.number);
        assertGt(settled, 0, "settle: storage was streamed");
        assertEq(_funds(token, r.payee) - payeeFunds, netPayee, "settle: payee gets only the streamed amount");
        (, uint256 payerFundsAfter,,) = payments.getAccountInfoIfSettled(token, r.payer);
        assertEq(payerFundsBefore - payerFundsAfter, settled, "settle: payer pays only the streamed amount");
        _assertFeeState(r, 0, reserve, "settle");

        // Consent termination: the termination fee is paid and the rest of the reserve is released
        payeeFunds = _funds(token, r.payee);
        (, uint256 lockupBefore,,) = payments.accounts(token, r.payer);
        uint256 streamingLockup = payments.getRail(r.railId).paymentRate * DEFAULT_LOCKUP_PERIOD;
        makeSignaturePass(r.payer);
        vm.prank(sp1);
        pdpServiceWithPayments.terminateService(r.dataSetId, abi.encode(FAKE_SIGNATURE));

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(r.dataSetId);
        FilecoinPayV1.RailView memory rail = payments.getRail(r.railId);
        assertEq(info.pendingOneTimePayments, 0, "terminate: fee flushed");
        assertEq(info.lifecycleReserveBalance, 0, "terminate: reserve released");
        assertEq(rail.lockupFixed, 0, "terminate: no fixed lockup left");
        assertEq(rail.endEpoch, block.number, "consent ends payment immediately");
        assertEq(_funds(token, r.payee) - payeeFunds, _netOfNetworkFee(terminateFee), "terminate: the termination fee");

        // Finalize: the reserve less the termination fee comes back to the payer
        payments.settleRail(r.railId, rail.endEpoch);
        (uint256 funds, uint256 lockupAfter,,) = payments.accounts(token, r.payer);
        assertEq(lockupBefore - lockupAfter, reserve + streamingLockup, "finalize: the whole reserve leaves lockup");
        assertEq(
            deposit - funds, settled + createFee + terminateFee, "finalize: storage, create fee and termination fee"
        );
    }

    function _lowReserveReplenishedOnNextAdd(IERC20 token, bytes32 termsId, uint8 decimals, uint256 price) internal {
        address payer = makeAddr("lowReservePayer");
        uint256 deposit = _scale(100e18, decimals);
        _fund(token, payer, deposit, deposit, deposit);
        Live memory l = _createWithPieces(payer, termsId);
        uint256 rateBefore = payments.getRail(l.railId).paymentRate;
        uint256 target = _scale(LIFECYCLE_RESERVE_TARGET, decimals);
        uint256 lowReserve = _scale(REPLENISH_THRESHOLD, decimals) - 1;
        _seedFeeState(l.dataSetId, 0, lowReserve);
        (, uint256 lockupBefore,,) = payments.accounts(token, payer);
        uint256 payeeFunds = _funds(token, l.payee);

        _addBatch(payer, l.dataSetId, BATCH, 1);

        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(l.dataSetId);
        assertEq(info.lifecycleReserveBalance, target, "reserve replenished to target");
        assertEq(payments.getRail(l.railId).lockupFixed, target, "lockupFixed mirrors");
        assertEq(info.pendingOneTimePayments, 0);
        uint256 newRate = payments.getRail(l.railId).paymentRate;
        assertEq(newRate, _rate((BATCH + 1) * PIECE_LEAVES, price, decimals));
        (, uint256 lockupAfter,,) = payments.accounts(token, payer);
        assertEq(
            lockupAfter - lockupBefore,
            (target - lowReserve) + (newRate - rateBefore) * DEFAULT_LOCKUP_PERIOD,
            "payer locks the top-up and the new storage lockup"
        );
        assertEq(_funds(token, l.payee), payeeFunds, "the top-up is not paid out");
    }

    // Creates a USDFC data set with BATCH pieces and starts proving.
    function _createWithPieces(address payer) internal returns (Live memory l) {
        return _createWithPieces(payer, bytes32(0));
    }

    // Creates a data set under the given terms (zero for USDFC) with BATCH pieces and starts proving.
    function _createWithPieces(address payer, bytes32 termsId) internal returns (Live memory l) {
        makeSignaturePass(payer);
        vm.prank(sp1);
        l.dataSetId =
            mockPDPVerifier.createDataSet(PDPListener(address(pdpServiceWithPayments)), _createPayload(payer, termsId));
        l.railId = pdpServiceWithPayments.getDataSet(l.dataSetId).pdpRailId;
        l.payee = payments.getRail(l.railId).to;
        _addBatch(payer, l.dataSetId, 0, BATCH);
        (uint64 maxPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        l.deadline = vm.getBlockNumber() + maxPeriod;
        _nextProvingPeriod(l.dataSetId, l.deadline - challengeWindow / 2, BATCH * PIECE_LEAVES);
    }

    function _addBatch(address payer, uint256 dataSetId, uint256 firstAdded, uint256 count) internal {
        Cids.Cid[] memory pieces = new Cids.Cid[](count);
        for (uint256 i = 0; i < count; i++) {
            pieces[i] =
                Cids.CommPv2FromDigest(0, uint8(PIECE_HEIGHT), keccak256(abi.encode("preexisting", firstAdded + i)));
        }
        makeSignaturePass(payer);
        mockPDPVerifier.addPieces(
            PDPListener(address(pdpServiceWithPayments)),
            dataSetId,
            firstAdded,
            pieces,
            nextClientDataSetId++,
            FAKE_SIGNATURE,
            new string[](0),
            new string[](0)
        );
    }

    // Proves the current period, then opens the next one.
    function _proveAndAdvance(Live memory l, uint256 leafCount) internal {
        (uint64 maxPeriod, uint256 challengeWindow,,) = pdpServiceWithPayments.getPDPConfig();
        vm.roll(l.deadline - challengeWindow / 2);
        vm.prank(address(mockPDPVerifier));
        pdpServiceWithPayments.possessionProven(l.dataSetId, leafCount, 12345, 5);
        vm.roll(l.deadline + 1);
        l.deadline += maxPeriod;
        _nextProvingPeriod(l.dataSetId, l.deadline - challengeWindow / 2, leafCount);
    }

    // Writes pendingOneTimePayments and lifecycleReserveBalance as an upstream build could have left them, keeping
    // the rail's fixed lockup equal to the reserve. Only lowers the fixed lockup.
    function _seedFeeState(uint256 dataSetId, uint256 pending, uint256 reserve) internal {
        uint256 railId = pdpServiceWithPayments.getDataSet(dataSetId).pdpRailId;
        if (reserve != payments.getRail(railId).lockupFixed) {
            vm.prank(address(pdpServiceWithPayments));
            payments.modifyRailLockup(railId, DEFAULT_LOCKUP_PERIOD, reserve);
        }
        bytes32 slot = bytes32(uint256(keccak256(abi.encode(dataSetId, DATA_SET_INFO_SLOT))) + 10);
        uint256 word = uint256(vm.load(address(pdpServiceWithPayments), slot));
        word = (word & ~((uint256(1) << 192) - 1)) | pending | (reserve << 96);
        vm.store(address(pdpServiceWithPayments), slot, bytes32(word));
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(dataSetId);
        assertEq(info.pendingOneTimePayments, pending, "seeded pending");
        assertEq(info.lifecycleReserveBalance, reserve, "seeded reserve");
    }

    function _assertFeeState(Run memory r, uint256 pending, uint256 reserve, string memory step) internal view {
        DataSetInfoView memory info = pdpServiceWithPayments.getDataSet(r.dataSetId);
        assertEq(info.pendingOneTimePayments, pending, string.concat(step, ": pendingOneTimePayments"));
        assertEq(info.lifecycleReserveBalance, reserve, string.concat(step, ": reserve"));
        assertEq(payments.getRail(r.railId).lockupFixed, reserve, string.concat(step, ": lockupFixed mirrors"));
    }

    function _sixDecimalTerms() internal returns (IERC20 token, bytes32 termsId) {
        token = IERC20(address(new ZeroPieceFeesSixDecimalToken()));
        termsId = FWSSStorageTermsModule(address(pdpServiceWithPayments))
            .registerStorageTerms(
                StorageTerms({
                token: address(token), tokenDecimals: 6, salt: bytes32(0), pricePerTiBPerMonth: 2_500_000
            })
            );
    }

    function _scale(uint256 amount, uint8 decimals) internal pure returns (uint256) {
        return amount / 10 ** (18 - decimals);
    }

    // Storage at the terms price plus the scaled data set fee, floored once per epoch, as upstream.
    function _rate(uint256 leafCount, uint256 price, uint8 decimals) internal pure returns (uint256) {
        uint256 monthlyStorage = Math.mulDiv(Cids.leafCountToRawSize(leafCount), price, TIB_IN_BYTES);
        return (monthlyStorage + _scale(DATASET_FEE_PER_MONTH, decimals)) / EPOCHS_PER_MONTH;
    }

    function _rateWithoutDataSetFee(uint256 leafCount, uint256 price) internal pure returns (uint256) {
        return Math.mulDiv(Cids.leafCountToRawSize(leafCount), price, TIB_IN_BYTES) / EPOCHS_PER_MONTH;
    }

    function _netOfNetworkFee(uint256 amount) internal view returns (uint256) {
        return amount - (amount * payments.NETWORK_FEE_NUMERATOR() + payments.NETWORK_FEE_DENOMINATOR() - 1)
            / payments.NETWORK_FEE_DENOMINATOR();
    }

    function _createPayload(address payer, bytes32 termsId) internal returns (bytes memory) {
        string[] memory keys = new string[](0);
        string[] memory values = new string[](0);
        if (termsId == bytes32(0)) {
            return abi.encode(payer, nextClientDataSetId++, keys, values, FAKE_SIGNATURE);
        }
        return abi.encode(payer, nextClientDataSetId++, keys, values, FAKE_SIGNATURE, termsId);
    }

    function _fund(IERC20 token, address payer, uint256 amount, uint256 rateAllowance, uint256 lockupAllowance)
        internal
    {
        vm.prank(payer);
        payments.setOperatorApproval(
            token, address(pdpServiceWithPayments), true, rateAllowance, lockupAllowance, DEFAULT_LOCKUP_PERIOD
        );
        require(token.transfer(payer, amount));
        vm.startPrank(payer);
        token.approve(address(payments), amount);
        payments.deposit(token, payer, amount);
        vm.stopPrank();
    }

    function _funds(IERC20 token, address account) internal view returns (uint256 funds) {
        (, funds,,) = payments.getAccountInfoIfSettled(token, account);
    }
}
