/// Delivery status for outgoing private direct messages.
///
/// Status indicators are only shown for local (outgoing) private messages.
/// Public mesh messages do not participate in this model.
enum DeliveryStatus {
  /// Message created locally; transport send not yet confirmed.
  pending,

  /// The recipient is out of range. The message is held on this device and
  /// goes out when they are reachable, or fails when its time runs out.
  queued,

  /// Payload was handed to the transport API successfully.
  sent,

  /// Recipient app accepted and processed the packet.
  delivered,

  /// Recipient opened the private thread.
  read,

  /// Transport or encoding failure; message was not delivered.
  failed,
}

/// Returns `true` if transitioning from [current] to [next] is a valid
/// status advancement.
///
/// Rules:
/// - [DeliveryStatus.read] is terminal.
/// - [DeliveryStatus.failed] may only come from [DeliveryStatus.pending] or
///   [DeliveryStatus.queued].
/// - A receipt outranks [DeliveryStatus.failed]: a message we gave up on can
///   still arrive through another phone, and the receipt proves that it did.
/// - Otherwise the status must advance strictly:
///   pending → queued → sent → delivered → read.
bool canAdvanceStatus(DeliveryStatus current, DeliveryStatus next) {
  if (current == DeliveryStatus.read) return false;
  if (current == DeliveryStatus.failed) {
    return next == DeliveryStatus.delivered || next == DeliveryStatus.read;
  }
  if (next == DeliveryStatus.failed) {
    return current == DeliveryStatus.pending ||
        current == DeliveryStatus.queued;
  }
  const order = [
    DeliveryStatus.pending,
    DeliveryStatus.queued,
    DeliveryStatus.sent,
    DeliveryStatus.delivered,
    DeliveryStatus.read,
  ];
  return order.indexOf(next) > order.indexOf(current);
}
