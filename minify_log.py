#!/usr/bin/env python3
import sys
import os

def minify_blktrace_log(input_file):
    # 입력받은 경로에서 파일명만 추출하여 'updated_'를 앞에 붙임
    dir_name = os.path.dirname(input_file)
    base_name = os.path.basename(input_file)
    output_file = os.path.join(dir_name, f"updated_{base_name}")

    print(f"🔍 원본 파일: [{input_file}]")
    print(f"📝 대상 파일: [{output_file}]")
    print("핵심 I/O(Write/Discard) 추출을 시작합니다...\n")
    
    total_lines = 0
    kept_lines = 0
    
    try:
        with open(input_file, 'r') as fin, open(output_file, 'w') as fout:
            for line in fin:
                total_lines += 1
                parts = line.split()
                
                # 1. 최소 5개의 열이 있는지 확인
                if len(parts) < 5:
                    continue
                    
                # 2. 필요한 데이터 형식 검증
                try:
                    action = parts[1]
                    rwbs = parts[2]
                    size_bytes = int(parts[4])
                    float(parts[0]) 
                    int(parts[3])
                except ValueError:
                    continue
                    
                # 3. 핵심 필터링 조건 (크기>0, Action='D', RWBS에 'D'나 'W' 포함)
                if size_bytes > 0 and action == 'D' and ('D' in rwbs or 'W' in rwbs):
                    fout.write(line)
                    kept_lines += 1
                    
                # 100만 줄마다 진행 상황 출력
                if total_lines % 1000000 == 0:
                    print(f"  ... {total_lines:,}줄 스캔 중 (현재 {kept_lines:,}줄 추출됨)")

        print("\n✅ [추출 완료]")
        print(f"원본 라인 수 : {total_lines:,} 줄")
        print(f"추출된 라인 수: {kept_lines:,} 줄")
        
        # 용량 축소 비율 계산
        orig_size = os.path.getsize(input_file) / (1024 * 1024)
        new_size = os.path.getsize(output_file) / (1024 * 1024)
        ratio = (new_size / orig_size) * 100 if orig_size > 0 else 0
        
        print("-" * 40)
        print(f"원본 파일 용량 : {orig_size:.1f} MB")
        print(f"경량화 파일 용량: {new_size:.1f} MB")
        print(f"👉 기존 용량의 ** {ratio:.1f}% ** 수준으로 대폭 축소되었습니다!")
        print(f"📁 저장 완료: {output_file}")
        print("-" * 40)
        
    except FileNotFoundError:
        print(f"\n❌ 에러: '{input_file}' 파일을 찾을 수 없습니다. 경로를 다시 확인해주세요.")
    except Exception as e:
        print(f"\n❌ 에러 발생: {e}")

if __name__ == "__main__":
    # 터미널에서 인자를 제대로 입력했는지 체크
    if len(sys.argv) != 2:
        print("사용법: python3 minify_log.py [원본_로그_파일_경로]")
        print("예시  : python3 minify_log.py /path/to/blkparse_all.txt")
        sys.exit(1)
        
    input_log_path = sys.argv[1]
    minify_blktrace_log(input_log_path)
