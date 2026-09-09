import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';
import 'package:generatormanagment/controllers/core_controller.dart';
import 'package:generatormanagment/controllers/month_controller.dart';
import 'package:generatormanagment/controllers/branch_controller.dart';
import 'package:generatormanagment/data/models/core_models.dart';
import 'package:generatormanagment/data/repositories/core_repositories.dart';

class AddSubscriberScreen extends StatefulWidget {
  final Subscriber? subscriber;
  const AddSubscriberScreen({super.key, this.subscriber});

  @override
  State<AddSubscriberScreen> createState() => _AddSubscriberScreenState();
}

class _AddSubscriberScreenState extends State<AddSubscriberScreen> {
  final CoreController controller = Get.find();
  final _formKey = GlobalKey<FormState>();

  final _nameCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  final _ampsCtrl = TextEditingController();

  Board? selectedBoard;
  Circuit? selectedCircuit;

  // v22 item 8: save-in-flight latch (double-tap guard).
  bool _saving = false;

  // R4: pricing category (commercial | standard | gold).
  late String _category =
      isEdit ? widget.subscriber!.category : SubscriberCategory.standard;

  // R5: circuit ids already held by an active subscriber in this branch; these
  // are excluded from the circuit picker (except the edited subscriber's own).
  Set<String> _takenCircuitIds = {};

  // v41 item 3: the picker's OWN full circuit list for the selected board.
  // The shared controller.circuits list is PAGINATED (first 100 only — nothing
  // in this form ever loads more pages), so boards with >100 جوزة silently
  // truncated the dropdown. The picker now fetches ALL of the board's circuits
  // directly (same repo + branch scope, same creation order); the paginated
  // circuits SCREEN is untouched.
  List<Circuit> _pickerCircuits = [];

  Future<void> _loadPickerCircuits(String boardId) async {
    final all = await CircuitRepository().getByBoardId(
      boardId,
      branchId: Get.find<BranchController>().scopeBranchId,
    );
    if (mounted) {
      setState(() => _pickerCircuits = all);
    } else {
      _pickerCircuits = all;
    }
  }

  bool get isEdit => widget.subscriber != null;

  // R4: human-readable category labels for the dropdown.
  Map<String, String> get _categoryLabels => {
        SubscriberCategory.commercial: 'cat_commercial'.tr,
        SubscriberCategory.standard: 'cat_standard'.tr,
        SubscriberCategory.gold: 'cat_gold'.tr,
      };

  @override
  void initState() {
    super.initState();
    if (isEdit) {
      _nameCtrl.text = widget.subscriber!.name;
      _phoneCtrl.text = widget.subscriber!.phone ?? "";
      _ampsCtrl.text = widget.subscriber!.amps.toString();
    }
    // Ensure boards are loaded
    _initData();
  }

  @override
  void dispose() {
    // v22 item 8: these were never disposed (leak).
    _nameCtrl.dispose();
    _phoneCtrl.dispose();
    _ampsCtrl.dispose();
    super.dispose();
  }

  Future<void> _initData() async {
    await controller.loadBoards();
    await _loadTakenCircuits();
    if (isEdit) {
      // Find and select the board
      selectedBoard = controller.boards.firstWhereOrNull(
        (b) => b.id == widget.subscriber!.boardId,
      );
      if (selectedBoard != null) {
        // v41 item 3: full (unpaginated) list so the subscriber's own circuit
        // is found even when it sits beyond the first 100.
        await _loadPickerCircuits(selectedBoard!.id);
        selectedCircuit = _pickerCircuits.firstWhereOrNull(
          (c) => c.id == widget.subscriber!.circuitId,
        );
      }
      if (mounted) setState(() {});
    }
  }

  // R5: load the set of circuit ids already taken by an active subscriber in
  // the current branch, then drop the edited subscriber's own circuit so it
  // stays selectable.
  Future<void> _loadTakenCircuits() async {
    final taken = await SubscriberRepository().takenCircuitIds(
      activeInMonth: Get.isRegistered<MonthController>()
          ? Get.find<MonthController>().selectedMonth.value
          : null,
      branchId: Get.find<BranchController>().writeBranchId,
    );
    if (isEdit) taken.remove(widget.subscriber!.circuitId);
    if (mounted) {
      setState(() {
        _takenCircuitIds = taken;
        // If the currently-selected circuit is now excluded, clear it.
        if (selectedCircuit != null &&
            _takenCircuitIds.contains(selectedCircuit!.id)) {
          selectedCircuit = null;
        }
      });
    } else {
      _takenCircuitIds = taken;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFE3F2FD), // Light blue background
      appBar: AppBar(
        title: Text(
          isEdit ? "edit_subscriber".tr : "add_subscriber".tr,
          style: const TextStyle(
            fontWeight: FontWeight.bold,
            color: Colors.white,
          ),
        ),
        backgroundColor: const Color(0xFF1565C0),
        iconTheme: const IconThemeData(color: Colors.white),
        elevation: 0,
        centerTitle: true,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              "subscriber_details".tr,
              style: const TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.bold,
                color: Color(0xFF1565C0),
              ),
            ),
            const SizedBox(height: 16),

            // White Card Form
            Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(20),
                boxShadow: [
                  BoxShadow(
                    color: Colors.blue.withOpacity(0.05),
                    blurRadius: 10,
                    offset: const Offset(0, 4),
                  ),
                ],
              ),
              child: Form(
                key: _formKey,
                child: Column(
                  children: [
                    _buildTextField(
                      controller: _nameCtrl,
                      label: "full_name".tr,
                      icon: Icons.person,
                      validator: (v) => v!.isEmpty ? "required".tr : null,
                    ),
                    const SizedBox(height: 20),

                    _buildTextField(
                      controller: _phoneCtrl,
                      label: "${"phone_number".tr} ${"optional".tr}",
                      icon: Icons.phone,
                      keyboardType: TextInputType.phone,
                    ),
                    const SizedBox(height: 20),

                    _buildTextField(
                      controller: _ampsCtrl,
                      label: "amps".tr,
                      icon: Icons.electric_bolt,
                      keyboardType: const TextInputType.numberWithOptions(
                        decimal: true,
                      ),
                      validator: (v) => v!.isEmpty ? "required".tr : null,
                    ),
                    const SizedBox(height: 20),

                    // Category Dropdown (R4)
                    DropdownButtonFormField<String>(
                      decoration: _inputDecoration(
                        "category".tr,
                        Icons.category,
                      ),
                      value: _category,
                      items: SubscriberCategory.all
                          .map(
                            (value) => DropdownMenuItem(
                              value: value,
                              child: Text(_categoryLabels[value] ?? value),
                            ),
                          )
                          .toList(),
                      onChanged: (val) {
                        if (val != null) setState(() => _category = val);
                      },
                    ),
                    const SizedBox(height: 20),

                    const Divider(height: 32),

                    // Board Dropdown
                    Obx(
                      () => DropdownButtonFormField<Board>(
                        decoration: _inputDecoration(
                          "board_name".tr,
                          Icons.developer_board,
                        ),
                        value: selectedBoard,
                        items: controller.boards
                            .map(
                              (b) => DropdownMenuItem(
                                value: b,
                                child: Text(b.name),
                              ),
                            )
                            .toList(),
                        onChanged: (val) async {
                          setState(() {
                            selectedBoard = val;
                            selectedCircuit = null;
                            // v41 review: clear SYNCHRONOUSLY (the old
                            // loadCircuits cleared before its first await) so
                            // the stale previous-board list can never be
                            // picked during the reload window.
                            _pickerCircuits = [];
                          });
                          if (val != null) {
                            // v41 item 3: full list for the picker.
                            await _loadPickerCircuits(val.id);
                            // R5: refresh taken-set when the board changes.
                            await _loadTakenCircuits();
                          }
                        },
                        validator: (v) => v == null ? "required".tr : null,
                      ),
                    ),

                    const SizedBox(height: 20),

                    // Circuit Dropdown (R5: exclude circuits already taken by
                    // an active subscriber in this branch). v41 item 3: fed by
                    // the form's own FULL list (_pickerCircuits — all of the
                    // board's circuits, not the paginated first page) with a
                    // bounded, scrollable menu; plain widget, NOT Obx (it no
                    // longer reads an observable — the Obx gotcha).
                    DropdownButtonFormField<Circuit>(
                      decoration: _inputDecoration(
                        "circuit_jawza".tr,
                        Icons.settings_input_component,
                      ),
                      value: selectedCircuit,
                      isExpanded: true,
                      menuMaxHeight: 420,
                      items: _pickerCircuits
                          .where((c) => !_takenCircuitIds.contains(c.id))
                          .map(
                            (c) => DropdownMenuItem(
                              value: c,
                              child: Text(c.name),
                            ),
                          )
                          .toList(),
                      onChanged: (val) {
                        setState(() {
                          selectedCircuit = val;
                        });
                      },
                      validator: (v) => v == null
                          ? (selectedBoard == null
                                ? "select_board_first".tr
                                : "required".tr)
                          : null,
                    ),

                    const SizedBox(height: 32),

                    SizedBox(
                      width: double.infinity,
                      child: FilledButton(
                        onPressed: _save,
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFF1565C0),
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        child: Text(
                          isEdit ? "save_changes".tr : "save_subscriber".tr,
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTextField({
    required TextEditingController controller,
    required String label,
    required IconData icon,
    TextInputType? keyboardType,
    String? Function(String?)? validator,
  }) {
    return TextFormField(
      controller: controller,
      keyboardType: keyboardType,
      decoration: _inputDecoration(label, icon),
      validator: validator,
    );
  }

  InputDecoration _inputDecoration(String label, IconData icon) {
    return InputDecoration(
      labelText: label,
      prefixIcon: Icon(icon, color: const Color(0xFF1565C0)),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: Colors.grey.shade300),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: Colors.grey.shade300),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: Color(0xFF1565C0), width: 2),
      ),
      filled: true,
      fillColor: Colors.grey[50],
    );
  }

  void _save() async {
    // v22 item 8: double-tap guard — a second tap while the first save awaits
    // would insert the subscriber TWICE (each call mints a new UUID).
    if (_saving) return;
    if (_formKey.currentState!.validate()) {
      final amps = double.tryParse(_ampsCtrl.text.trim());
      // v35 audit BUG 4: amps must be a POSITIVE number — 0 would count the
      // subscriber permanently paid; a negative corrupts amps/expected totals.
      if (amps == null || amps.isNaN || amps <= 0) {
        Get.snackbar(
          "error".tr,
          "amps_invalid".tr,
          backgroundColor: Colors.red,
          colorText: Colors.white,
        );
        return;
      }
      // Subscribers are shared across all accountants (the owner's common
      // customer base), so accountantId is left null = shared.
      final sub = Subscriber(
        id: isEdit ? widget.subscriber!.id : const Uuid().v4(),
        name: _nameCtrl.text,
        phone: _phoneCtrl.text,
        amps: amps,
        boardId: selectedBoard!.id,
        circuitId: selectedCircuit!.id,
        category: _category,
        accountantId: null,
        // Preserve original status/createdAt when editing.
        status: isEdit ? widget.subscriber!.status : 'active',
        createdAt: isEdit ? widget.subscriber!.createdAt : null,
      );

      setState(() => _saving = true);
      try {
        // v45: an amps change applies from the selected month ONWARD —
        // earlier months keep the value they were billed on. Folded into the
        // success message: a snackbar raised BEFORE Get.back() is what GetX
        // closes instead of popping the screen (review finding).
        String? ampsNote;
        if (isEdit) {
          await controller.updateSubscriber(sub);
          if (widget.subscriber!.amps != sub.amps &&
              Get.isRegistered<MonthController>()) {
            ampsNote = '${'amps_effective_from'.tr} '
                '(${Get.find<MonthController>().selectedMonth.value})';
          }
        } else {
          await controller.addSubscriber(sub);
        }

        Get.back();
        Get.snackbar(
          "success".tr,
          ampsNote ??
              (isEdit ? "subscriber_updated".tr : "subscriber_added".tr),
          backgroundColor: Colors.green,
          colorText: Colors.white,
          margin: const EdgeInsets.all(16),
        );
      } on ValidationException catch (e) {
        // R7/R8: socket already taken or duplicate name — keep the screen open.
        Get.snackbar(
          'error'.tr,
          e.messageKey.tr,
          backgroundColor: Colors.redAccent,
          colorText: Colors.white,
        );
      } catch (e) {
        // v22 item 8: any other failure must SURFACE (was silently swallowed
        // by the zone, leaving the screen open with zero feedback).
        Get.snackbar(
          'error'.tr,
          '$e',
          backgroundColor: Colors.redAccent,
          colorText: Colors.white,
        );
      } finally {
        if (mounted) setState(() => _saving = false);
      }
    }
  }
}
