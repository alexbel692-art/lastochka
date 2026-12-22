import 'package:flutter_test/flutter_test.dart';
import 'package:lastochka/chat/share_in.dart';

void main() {
  test('«Поделиться»: разбор присланного', () {
    final s = SharedIn.parse({'text': ' https://example.org ', 'files': ['/a/1.jpg', 5, '', null, '/a/b.pdf']});
    expect(s.text, 'https://example.org');
    expect(s.files, ['/a/1.jpg', '/a/b.pdf']);
    expect(SharedIn.parse({'text': '  '}).isEmpty, isTrue);
    expect(SharedIn.parse('мусор').isEmpty, isTrue);
    expect(SharedIn.parse({'files': 'не список'}).isEmpty, isTrue);
  });

  test('«Поделиться»: что фото, что видео, что файл', () {
    expect(sharedIsPhoto('/x/IMG_1.HEIC'), isTrue);
    expect(sharedIsVideo('/x/clip.MOV'), isTrue);
    expect(sharedIsPhoto('/x/фото.jpg/договор.pdf'), isFalse);
    expect(sharedIsVideo('/x/song.mp3'), isFalse);
  });
}
