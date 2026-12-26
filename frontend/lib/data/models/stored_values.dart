// These read a stored value and never throw. One report that throws stops the
// match list for the whole team. The app writes the right types, but an edit in
// the Firebase console can store "12" for 12.

num? asNum(Object? value) {
  final number = value is String ? num.tryParse(value) : value;
  return number is num && number.isFinite ? number : null;
}

int? asInt(Object? value) => asNum(value)?.toInt();

bool asBool(Object? value) =>
    value == true || (value is String && value.toLowerCase() == 'true');

String? asString(Object? value) =>
    value is String || value is num || value is bool ? '$value' : null;
